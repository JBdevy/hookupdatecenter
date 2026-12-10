import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

#if os(macOS)

@MainActor final class MIDIEditorWindows: NSObject, NSWindowDelegate {
    static let shared = MIDIEditorWindows()
    private var windows: [UUID: NSWindow] = [:]
    func closeAll() {
        // Reopening a copy can preserve every UUID. Retire the editing session
        // explicitly so its note selection and pending sheets cannot survive.
        let closing = Array(windows.values)
        windows.removeAll()
        for window in closing { window.close() }
    }
    func open(show: ShowController, item: UUID) {
        guard let track = show.current?.tracks.first(where: { $0.clips.contains { $0.id == item && $0.midi != nil } }) else { return }
        if let window = windows[item] { window.title = track.name; ProjectionWindow.presentWorkspaceWindow(window); return }
        let window = NSWindow(contentRect: CGRect(x: 120, y: 160, width: 980, height: 610), styleMask: [.titled,.closable,.resizable,.miniaturizable], backing: .buffered, defer: false)
        window.title = track.name; window.minSize = CGSize(width: 760,height: 440)
        window.isReleasedWhenClosed = false; window.delegate = self
        window.contentView = NSHostingView(rootView: ItemMIDIEditor(show: show, project: show.snapshot.project.id,
            item: item, updateTitle: { [weak window] in window?.title = $0 }, close: { [weak window] in window?.close() }).interfaceScaled())
        InterfaceScaling.shared.register(window)
        windows[item] = window; window.center(); ProjectionWindow.presentWorkspaceWindow(window)
    }
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        windows = windows.filter { $0.value !== window }
    }
}

private struct ItemMIDIEditor: View {
    @ObservedObject var show: ShowController
    let project: UUID
    let item: UUID
    let updateTitle: (String) -> Void
    let close: () -> Void
    var body: some View {
        let transport = show.snapshot.transport
        MIDIEditor(show: show, project: project, item: item,
            cursor: transport.playing ? transport.position : transport.editPosition ?? transport.position, updateTitle: updateTitle, close: close)
    }
}

#endif

struct MIDIPianoViewport {
    var scale = 100.0
    var keyHeight = 18.0
    var zoomMemory: Double?
    var heightMemory: Double?
}

struct RecordingPianoPreview: View {
    @ObservedObject private var recorder = TrackRecording.shared
    @ObservedObject private var selectionUpdates: ShowTrackSelectionPresentation
    @State private var manualTime: ManualTime?
    @State private var pitchOffset: Double?
    @State private var cache = PreviewProjectCache()
    @State private var toolbar = ToolbarState()
    let show: ShowController
    let active: Bool
    let viewport: Binding<MIDIPianoViewport>?
    let detached: Bool
    let toggleDock: (() -> Void)?

    init(show: ShowController, active: Bool = true, viewport: Binding<MIDIPianoViewport>? = nil,
         detached: Bool = false, toggleDock: (() -> Void)? = nil) {
        self.show = show
        self.active = active
        self.viewport = viewport
        self.detached = detached
        self.toggleDock = toggleDock
        _selectionUpdates = ObservedObject(wrappedValue: show.trackSelectionPresentation)
    }

    private let keyboardWidth: CGFloat = 42
    private let rulerHeight: CGFloat = 23
    private let scrollbarSize: CGFloat = 13

    private struct TimeScope: Equatable {
        let song: UUID?
        let playing: Bool
        let session: UUID?
        let pass: Int?
    }
    private struct ManualTime {
        let scope: TimeScope
        let left: Double
        let cursor: Double
    }
    private struct ToolbarState: Equatable {
        var item: UUID?
        var editable = false
    }

    var body: some View {
        MIDIEditor(show: show, project: show.snapshot.project.id, item: toolbar.item,
            previewEditable: toolbar.editable, close: {}, viewport: viewport, detached: detached,
            toggleDock: toggleDock, preview: { controls in
                active ? AnyView(playbackGrid(controls)) : AnyView(Color.clear)
            }).accessibilityLabel("MIDI Preview")
    }

    private func playbackGrid(_ controls: MIDIPreviewEditorControls) -> some View {
        TimelinePlaybackLayer(show: show, minimumInterval: 1.0 / 30) { playback in
            let transport = show.timelinePlaybackTransport
            let playing = transport.playing || transport.paused == true
            let cursor = playing ? playback.mainPosition : transport.editPosition ?? transport.position
            let pass = recorder.midiPreviewPass(at: cursor)
            let takes = pass?.currentPassReady == true ? LiveRecordingPreview.shared.takes.values.filter { $0.midiHistory != nil } : []
            let song = show.current
            let item = recorder.recording ? nil : song?.tracks.first { $0.id == show.selectedTrackForActions }?.clips.lazy
                .filter { $0.midi != nil && $0.startTime <= cursor && cursor < $0.startTime + $0.duration }
                .max { $0.startTime < $1.startTime }
            let beat = song.map { meter in
                let section = meter.tempoSection(at: cursor)
                return section.barSeconds / Double(section.beats)
            } ?? 0.5
            let scope = TimeScope(song: transport.songId, playing: playing, session: pass?.session, pass: pass?.index)
            let editable = !playing && !transport.subPlay.playing && !recorder.recording && item?.frozenMIDI != true
            let state = ToolbarState(item: item?.id, editable: editable && item != nil)
            // The clock repaints the grid. Controls update at an item or
            // playback-state boundary, keeping the toolbar out of each frame.
            previewGrid(controls, playing: playing, cursor: cursor, song: song, item: item,
                beat: beat, scope: scope, passStart: pass?.start, recording: recorder.recording,
                editable: editable, takes: Array(takes))
                .onAppear { if toolbar != state { toolbar = state } }
                .onChange(of: state) { toolbar = $0 }
        }
    }

    private func previewGrid(_ controls: MIDIPreviewEditorControls, playing: Bool, cursor: Double, song: Song?,
                             item: AudioClip?, beat: Double, scope: TimeScope, passStart: Double?, recording: Bool,
                             editable: Bool, takes: [RecordingPreviewTake]) -> some View {
        let keyHeight = controls.height
        return TimelineCursorAppearance(playback: playing, secondary: false, merged: false) { cursorColor in
                GeometryReader { window in
                    let gridWidth = max(1, window.size.width - scrollbarSize)
                    let gridHeight = max(1, window.size.height - scrollbarSize)
                    let timeSpan = max(1, gridWidth - keyboardWidth) * beat / controls.zoom
                    let center = timeSpan * 0.5
                    let firstTime = playing ? min(cursor, passStart ?? -timeSpan / 2) : -timeSpan / 2
                    let lastTime = max(firstTime + timeSpan, cursor + timeSpan - center, recording ? 0 : song?.duration ?? 0)
                    let maximumLeft = max(firstTime, lastTime - timeSpan)
                    let scroll = manualTime.flatMap {
                        $0.scope == scope && (!playing || cursor + 0.03 >= $0.cursor) ? $0.left : nil
                    }
                    let automaticLeft = playing
                        ? cache.playbackOrigin(scope: scope, cursor: cursor, span: timeSpan)
                        : cursor - center
                    let followLeft = min(maximumLeft, max(firstTime, automaticLeft))
                    let left = min(maximumLeft, max(firstTime, scroll ?? followLeft))
                    let _ = cache.rememberViewport(scope: scope, left: left)
                    let scrollTime: (Double) -> Void = { value in
                        let target = min(maximumLeft, max(firstTime, value))
                        guard abs(target - left) > 0.000001 else { return }
                        manualTime = playing && abs(target - followLeft) < 0.000001 ? nil :
                            ManualTime(scope: scope, left: target, cursor: cursor)
                    }
                    let visibleKeys = min(128, Double(max(1, gridHeight - rulerHeight) / keyHeight))
                    let histories = takes.compactMap(\.midiHistory)
                    let _ = cache.notes(song: song, item: item, revision: show.projectRevision)
                    let playbackNotes = cache.trackNotes(song: song, track: show.selectedTrackForActions, revision: show.projectRevision)
                    let latestPlayback = playbackNotes.last { $0.start <= cursor }.map {
                        RecordedNoteSpan(pitch: $0.pitch, start: $0.start)
                    }
                    let latestNote = histories.compactMap(\.latestNoteOn)
                        .filter { controls.filter == 0 || $0.channel == controls.filter }.max { $0.start < $1.start } ?? (playing ? latestPlayback : nil)
                    let litPitches: Set<Int> = playing ? Set(playbackNotes.lazy.filter {
                        (controls.filter == 0 || $0.channel == controls.filter) && $0.start <= cursor && cursor < $0.end
                    }.map(\.pitch)) : []
                    let ticks = cache.ticks(song: song, revision: show.projectRevision, left: left, span: timeSpan,
                                            scale: max(1, gridWidth - keyboardWidth) / timeSpan)
                    let preferredPitch = 67 - visibleKeys / 2
                    let topPitch = MIDIPianoLimits.topRow(pitchOffset ?? preferredPitch, visibleRows: visibleKeys)
                    let followNote: (RecordedNoteSpan?) -> Void = { note in
                        guard let note else { return }
                        let row = Double(127 - note.pitch)
                        if row < topPitch + 1 || row + 2 > topPitch + visibleKeys {
                            pitchOffset = min(128 - visibleKeys, max(0, row - visibleKeys / 2))
                        }
                    }
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            Canvas { context, size in
                                draw(context, size: size, takes: takes, notes: (editable && item != nil ? cache.trackNotes(excluding: item!.id) : playbackNotes).filter { controls.filter == 0 || $0.channel == controls.filter }, ticks: ticks,
                                     gridLines: Self.gridLines(item: item, segments: cache.itemSegments, left: left, span: timeSpan,
                                                               pixelsPerSecond: max(1, gridWidth - keyboardWidth) / timeSpan),
                                     left: left, timeSpan: timeSpan,
                                     topPitch: topPitch, cursor: cursor, color: cursorColor, recording: recording, keyHeight: keyHeight, channel: controls.filter)
                            }
                            .overlay {
                                MIDIPreviewInput(controls: controls, clip: editable ? item : nil, segments: editable ? cache.itemSegments : [],
                                    lit: litPitches, cursor: cursor, left: left, pixelsPerSecond: max(1, gridWidth - keyboardWidth) / timeSpan,
                                    topPitch: topPitch, keys: keyboardWidth, ruler: rulerHeight, zoomAt: { next, x in
                                    if !playing || manualTime != nil {
                                        let anchor = max(0, x - keyboardWidth) * beat
                                        let target = left + anchor * (1 / controls.zoom - 1 / next)
                                        manualTime = ManualTime(scope: scope, left: target, cursor: cursor)
                                    }
                                    controls.changeZoom(next)
                                }, scroll: { delta in
                                    if delta.x != 0 {
                                        scrollTime(left - delta.x * timeSpan / max(1, gridWidth - keyboardWidth))
                                    }
                                    if delta.y != 0 {
                                        pitchOffset = min(128 - visibleKeys, max(0, topPitch - delta.y / keyHeight))
                                    }
                                }, click: { point, flags in
                                    guard point.x >= keyboardWidth, let song = show.current else { return }
                                    let scale = max(1, gridWidth - keyboardWidth) / timeSpan
                                    let time = TimelineTempo.snap(left + (point.x - keyboardWidth) / scale, song: song,
                                        pixelsPerSecond: scale, enabled: controls.snapEnabled && !flags.contains(.shift),
                                        includeItemEdges: true)
                                    if !playing {
                                        manualTime = ManualTime(scope: scope, left: left, cursor: time)
                                    }
                                    #if os(macOS)
                                    let editPreference = TimelineEditPreferences.desktop
                                    #else
                                    let editPreference = TimelineEditPreferences.native
                                    #endif
                                    show.send(point.y < rulerHeight ? TimelineEditPreferences.seekCommand(editPreference) : .editSeek, value: time)
                                })
                            }.frame(width: gridWidth, height: gridHeight)
                            MIDIPreviewScrollBar(vertical: true, position: topPitch, first: 0, last: 128,
                                                 visible: visibleKeys, step: 1) { pitchOffset = $0 }
                                .frame(width: scrollbarSize, height: gridHeight)
                        }
                        HStack(spacing: 0) {
                            Color(white: 0.14).frame(width: keyboardWidth, height: scrollbarSize)
                            MIDIPreviewScrollBar(vertical: false, position: left, first: firstTime, last: lastTime,
                                                 visible: timeSpan, step: beat, changed: scrollTime)
                            .frame(width: max(1, gridWidth-keyboardWidth), height: scrollbarSize)
                            Color(white: 0.14).frame(width: scrollbarSize, height: scrollbarSize)
                        }
                    }
                    .onChange(of: scope) { _ in manualTime = nil }
                    .onAppear { followNote(latestNote) }
                    .onChange(of: latestNote, perform: followNote)
                    .onChange(of: cursor) { value in
                        if let manualTime, playing ? value + 0.03 < manualTime.cursor : abs(value - manualTime.cursor) > 0.000001 {
                            self.manualTime = nil
                        }
                    }
                }
        }
    }

    private final class PreviewProjectCache {
        private var identity: UUID?, songID: UUID?, revision: UInt64?
        private(set) var itemSegments: [AudioClip] = []
        private var noteValues: [MIDIPlaybackNote] = []
        private var tempo: [TimelineTempoSection] = []
        private var labels = TimelineTimeRuler.MusicalLabels(sections: [])
        private var viewport: (scope: TimeScope, left: Double)?
        func playbackOrigin(scope: TimeScope, cursor: Double, span: Double) -> Double {
            // Keep the current viewport until the needle reaches its center.
            // A seek or a new recording pass outside it reveals the new position.
            if let viewport, viewport.scope.song == scope.song,
               viewport.scope.session == scope.session, viewport.scope.pass == scope.pass,
               cursor >= viewport.left, cursor < viewport.left + span {
                return max(viewport.left, cursor - span / 2)
            }
            return cursor - span * 0.1
        }
        func rememberViewport(scope: TimeScope, left: Double) {
            viewport = (scope, left)
        }
        private var trackIdentity: UUID?, trackLoaded = false
        private var trackClips: [(id: UUID, notes: [MIDIPlaybackNote])] = []
        private(set) var trackNoteValues: [MIDIPlaybackNote] = []
        private func prepare(_ song: Song?, revision: UInt64) {
            guard songID != song?.id || self.revision != revision else { return }
            identity = nil; songID = song?.id; self.revision = revision
            noteValues = []; tempo = []
            trackLoaded = false; trackClips = []; trackNoteValues = []
        }
        /// Every MIDI item of the selected track, so the grid shows the whole
        /// track rather than only the item under the cursor.
        func trackNotes(song: Song?, track: UUID?, revision: UInt64) -> [MIDIPlaybackNote] {
            prepare(song, revision: revision)
            guard !trackLoaded || trackIdentity != track else { return trackNoteValues }
            trackLoaded = true; trackIdentity = track
            let clips = song?.tracks.first { $0.id == track }?.clips.filter { $0.midi != nil } ?? []
            trackClips = clips.compactMap { clip in
                guard let song else { return nil }
                var shown = clip
                shown.muted = false; shown.gain = 1; shown.fadeIn = nil; shown.fadeOut = nil
                return (clip.id, song.midiPlaybackNotes(in: shown))
            }
            trackNoteValues = trackClips.flatMap(\.notes).sorted { $0.start < $1.start }
            return trackNoteValues
        }
        func trackNotes(excluding item: UUID) -> [MIDIPlaybackNote] {
            trackClips.filter { $0.id != item }.flatMap(\.notes)
        }
        func notes(song: Song?, item: AudioClip?, revision: UInt64) -> [MIDIPlaybackNote] {
            prepare(song, revision: revision)
            guard identity != item?.id else { return noteValues }
            identity = item?.id
            itemSegments = item.flatMap { song?.tempoAudioSegments($0) } ?? []
            if var item, let song {
                item.muted = false; item.gain = 1; item.fadeIn = nil; item.fadeOut = nil
                noteValues = song.midiPlaybackNotes(in: item)
            } else { noteValues = [] }
            return noteValues
        }
        func ticks(song: Song?, revision: UInt64, left: Double, span: Double, scale: Double) -> [TimelineTimeRuler.Tick] {
            prepare(song, revision: revision)
            let end = left + span
            guard let song, end > 0 else { return [] }
            if (tempo.last?.end ?? 0) < end {
                tempo = song.tempoSections(until: max(song.duration, end + 120))
                labels = TimelineTimeRuler.MusicalLabels(sections: tempo)
            }
            return TimelineTimeRuler.ticks(in: tempo, from: max(0, left), to: end,
                                           pixelsPerSecond: scale, divisions: song.projectTime.divisions, musical: labels)
        }
    }

    /// The item's grid (division, triplet, dotted or swing) as timeline times, thinned
    /// by powers of two so the lines stay at least 4 points apart.
    static func gridLines(item: AudioClip?, segments: [AudioClip], left: Double, span: Double, pixelsPerSecond: Double) -> [Double] {
        guard let item, let midi = item.midi, midi.sourceBPM > 0, pixelsPerSecond > 0 else { return [] }
        let grid = midi.grid, step = grid.step, secondsPerBeat = 60 / midi.sourceBPM
        guard step > 0, step.isFinite else { return [] }
        var result: [Double] = []
        for segment in segments.isEmpty ? [item] : segments where segment.audioRate > 0 {
            let from = max(left, segment.startTime), to = min(left + span, segment.startTime + segment.duration)
            guard to > from else { continue }
            let beatAt = { (time: Double) in (segment.sourceOffset + (time - segment.startTime) * segment.audioRate) / secondsPerBeat }
            let pointsPerBeat = pixelsPerSecond * secondsPerBeat / segment.audioRate
            var stride = 1
            while Double(stride) * step * pointsPerBeat < 4 && stride < 1 << 20 { stride *= 2 }
            let first = beatAt(from), last = beatAt(to)
            var index = max(0, Int(floor(first / step)) / stride * stride)
            while result.count < 4096 {
                let beat = grid.line(index)
                if beat > last { break }
                if beat >= first { result.append(segment.startTime + (beat * secondsPerBeat - segment.sourceOffset) / segment.audioRate) }
                index += stride
            }
        }
        return result
    }

    private func draw(_ context: GraphicsContext, size: CGSize, takes: [RecordingPreviewTake],
                      notes: [MIDIPlaybackNote], ticks: [TimelineTimeRuler.Tick], gridLines: [Double] = [],
                      left: Double, timeSpan: Double, topPitch: Double,
                      cursor: Double, color: Color, recording: Bool, keyHeight: CGFloat, channel: Int) {
        let width = max(1, size.width - keyboardWidth)
        func x(_ time: Double) -> CGFloat { keyboardWidth + (time - left) * width / timeSpan }
        func y(_ pitch: Int) -> CGFloat { rulerHeight + (Double(127 - pitch) - topPitch) * keyHeight }
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.14)))
        var keys = context
        keys.clip(to: Path(CGRect(x: 0, y: rulerHeight, width: size.width, height: max(0, size.height-rulerHeight))))
        let highest = min(127, 127 - Int(topPitch))
        let lowest = max(0, highest - Int(ceil(size.height / keyHeight)))
        for pitch in lowest...highest {
            let black = MIDIPianoKeyboard.isBlack(pitch)
            keys.fill(Path(CGRect(x: 0, y: y(pitch), width: size.width, height: keyHeight)),
                      with: .color(Color(white: black ? 0.10 : 0.15)))
        }
        MIDIPianoKeyboard.draw(in: &keys, pitches: lowest...highest, keyHeight: keyHeight, rowTop: y)
        var grid = context
        grid.clip(to: Path(CGRect(x: keyboardWidth, y: 0, width: width, height: size.height)))
        grid.fill(Path(CGRect(x: keyboardWidth, y: 0, width: width, height: rulerHeight)), with: .color(Color(white: 0.105)))
        for time in gridLines {
            grid.fill(Path(CGRect(x: x(time), y: rulerHeight, width: 0.5, height: max(0, size.height - rulerHeight))),
                      with: .color(.white.opacity(0.17)))
        }
        for tick in ticks {
            let edge = x(tick.time)
            let top = tick.primary ? 0 : rulerHeight - 7
            // With an item, its own grid draws the subdivision lines instead of the project's.
            let bottom = tick.drawsInGrid && (tick.primary || gridLines.isEmpty) ? size.height : rulerHeight
            grid.fill(Path(CGRect(x: edge, y: top, width: 1, height: max(0, bottom-top))), with: .color(.white.opacity(tick.primary ? 0.31 : 0.17)))
            if !tick.label.isEmpty {
                grid.draw(Text(verbatim: tick.label).font(.jarasSystem(size: 10, weight: .semibold)).foregroundColor(.white),
                          at: CGPoint(x: edge + 3, y: 2), anchor: .topLeading)
            }
        }
        if !recording {
            var content = grid
            content.clip(to: Path(CGRect(x: keyboardWidth, y: rulerHeight, width: width, height: max(0, size.height-rulerHeight))))
            for note in notes where note.end > left && note.start < left + timeSpan {
                let inset = MIDIPianoLimits.noteInset(keyHeight)
                let bounds = CGRect(x: x(note.start), y: y(note.pitch) + inset, width: max(1, x(note.end) - x(note.start)), height: max(1, keyHeight - 2 * inset))
                content.fill(Path(roundedRect: bounds, cornerRadius: min(2, bounds.height / 2)), with: .color(MIDINoteColor.color(pitch: note.pitch)))
                RecordingPreviewTake.drawNoteLabel(in: &content, rect: bounds, pitch: note.pitch, velocity: note.velocity)
            }
        }
        if recording, cursor >= left {
            var notes = keys
            notes.clip(to: Path(CGRect(x: keyboardWidth, y: rulerHeight, width: width, height: max(0, size.height-rulerHeight))))
            for take in takes {
                take.drawNotes(in: &notes, from: left, to: min(cursor, left+timeSpan), x: x, y: y,
                               height: max(1, keyHeight-1), color: JarasTheme.green, labels: true, channel: channel)
            }
        }
        let needle = x(cursor)
        if cursor >= left && cursor <= left+timeSpan {
            grid.fill(Path(CGRect(x: needle-0.75, y: rulerHeight, width: 1.5, height: size.height-rulerHeight)), with: .color(color))
            grid.fill(Path(TimelineNeedleHead.path(centerX: needle, top: 0, tip: rulerHeight)), with: .color(color))
        }
    }
}

private struct MIDIPreviewEditorControls {
    let zoom, height: Double
    var keyFit = MIDIPianoKeyFit()
    var hoverNote: MIDIHoverNote? = nil
    var auditionTrack: UUID? = nil
    let changeZoom, changeHeight: (Double) -> Void
    let velocity, filter: Int
    let snapEnabled: Bool
    let selected: Set<UUID>
    let select: (Set<UUID>) -> Void
    let commit: ([MIDINote]) -> Void
    let insertChord: (LibraryMIDIChord) -> Bool
    let undo, redo: () -> Void
}
/// Whether a dockable panel, such as the MIDI Preview or the Quantize, shows.
final class MIDIPreviewVisibility: ObservableObject {
    @Published private(set) var active = false
    func setActive(_ value: Bool) {
        if active != value { active = value }
    }
}

#if os(macOS)
private struct MIDIPreviewInput: NSViewRepresentable {
    let controls: MIDIPreviewEditorControls
    let clip: AudioClip?
    let segments: [AudioClip]
    var lit: Set<Int> = []
    let cursor, left, pixelsPerSecond, topPitch: Double
    let keys, ruler: CGFloat
    let zoomAt: (Double, CGFloat) -> Void
    let scroll: (CGPoint) -> Void
    let click: (CGPoint, NSEvent.ModifierFlags) -> Void

    func makeNSView(context: Context) -> InputView { InputView() }
    func updateNSView(_ view: InputView, context: Context) {
        view.wheelHeight = controls.height
        view.heightChanged = controls.changeHeight
        view.keyFit = controls.keyFit
        view.hoverNote = controls.hoverNote
        view.auditionTrack = controls.auditionTrack
        if view.litPitches != lit { view.litPitches = lit }
        if view.bounds.height > 0 { controls.keyFit.report(view.bounds.height - ruler) }
        view.wheelScale = controls.zoom
        view.zoomAt = zoomAt
        view.scroll = scroll
        view.click = click
        if view.previewItem != clip?.id { view.cancelPreviewGesture(); view.previewItem = clip?.id }
        view.isEditable = clip != nil
        view.snapEnabled = controls.snapEnabled
        view.creationVelocity = controls.velocity
        view.channelFilter = controls.filter
        view.insertChord = controls.insertChord
        view.commit = controls.commit; view.selectionChanged = controls.select
        view.undoEdit = controls.undo; view.redoEdit = controls.redo
        view.previewLayout = .init(left: left, pixelsPerSecond: pixelsPerSecond, topPitch: topPitch, keys: keys, ruler: ruler)
        if let clip {
            view.update(clip: clip, selected: controls.selected, scale: controls.zoom, keyHeight: controls.height,
                        cursor: cursor, width: view.bounds.width, segments: segments)
        }
        view.needsDisplay = true
    }

    final class InputView: MIDIPianoCanvas {
        var previewItem: UUID?
        var wheelHeight = 18.0
        var heightChanged: ((Double) -> Void)?
        var keyFit: MIDIPianoKeyFit?
        private var keyArea: CGFloat { bounds.height - (previewLayout?.ruler ?? rulerHeight) }
        override func layout() { super.layout(); keyFit?.report(keyArea) }
        var wheelScale = 100.0
        var zoomAt: ((Double, CGFloat) -> Void)?
        private var wheelGesture = MIDIPianoWheelGesture()
        var scroll: ((CGPoint) -> Void)?
        var click: ((CGPoint, NSEvent.ModifierFlags) -> Void)?
        private var canInteract: Bool {
            window?.attachedSheet == nil && !NativeTimelineInputGate.shared.isBlocked(window)
        }

        override func scrollWheel(with event: NSEvent) {
            guard canInteract else { return }
            guard let motion = wheelGesture.motion(for: event) else { return }
            let scale = convert(CGSize(width: 1, height: 1), to: nil)
            switch motion {
            case .height(let factor):
                keyFit?.report(keyArea)
                let range = MIDIPianoLimits.height(fitting: keyArea)
                wheelHeight = min(range.upperBound,max(range.lowerBound,wheelHeight * factor))
                heightChanged?(wheelHeight)
            case .vertical(let delta):
                scroll?(CGPoint(x: 0, y: delta / max(0.01, abs(scale.height))))
            case .horizontal(let delta):
                scroll?(CGPoint(x: delta / max(0.01, abs(scale.width)), y: 0))
            case .zoom(let factor):
                let next = min(Self.zoomRange.upperBound, max(Self.zoomRange.lowerBound, wheelScale * factor))
                guard next != wheelScale else { return }
                wheelScale = next
                zoomAt?(next, convert(event.locationInWindow, from: nil).x)
            }
        }

        private var emptyPress: CGPoint?

        override func mouseDown(with event: NSEvent) {
            emptyPress = nil
            guard canInteract, !event.modifierFlags.contains(.control) else { return }
            if pressKeyboard(event) { return }
            let point = convert(event.locationInWindow, from: nil)
            if isEditable, let layout = previewLayout, point.y >= layout.ruler, point.x >= layout.keys {
                if event.clickCount == 1 && !hasNote(at: point) { emptyPress = point }
                super.mouseDown(with: event)
            } else {
                click?(point, event.modifierFlags)
            }
        }
        override func mouseDragged(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            if let press = emptyPress, hypot(point.x-press.x, point.y-press.y) > 3 { emptyPress = nil }
            super.mouseDragged(with: event)
        }
        override func mouseUp(with event: NSEvent) {
            super.mouseUp(with: event)
            if let press = emptyPress, isEditable, canInteract { click?(press, event.modifierFlags) }
            emptyPress = nil
        }
        override func draw(_ dirtyRect: NSRect) {
            if let layout = previewLayout, keyHeight > 0 {
                // Drawn over the SwiftUI keyboard so pressed and playing keys light up.
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: CGRect(x: 0, y: layout.ruler, width: layout.keys, height: max(0, bounds.height - layout.ruler))).addClip()
                let highest = min(127, 127 - Int(layout.topPitch))
                let lowest = max(0, highest - Int(ceil(bounds.height / keyHeight)))
                drawPianoKeys(pitches: lowest...max(lowest, highest), lit: keyboardLit(litPitches))
                NSGraphicsContext.restoreGraphicsState()
            }
            guard isEditable, let layout = previewLayout else { return }
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSBezierPath(rect: bounds.intersection(CGRect(x: layout.keys, y: layout.ruler,
                width: max(0,bounds.width-layout.keys), height: max(0,bounds.height-layout.ruler)))).addClip()
            drawNotes(in: dirtyRect)
        }
    }
}

private struct MIDIPreviewScrollBar: NSViewRepresentable {
    let vertical: Bool
    let position: Double
    let first: Double
    let last: Double
    let visible: Double
    let step: Double
    let changed: (Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScroller {
        let bar = NSScroller(frame: CGRect(x: 0, y: 0, width: vertical ? 13 : 100, height: vertical ? 100 : 13))
        bar.scrollerStyle = .legacy
        bar.controlSize = .small
        bar.target = context.coordinator
        bar.action = #selector(Coordinator.move(_:))
        bar.setAccessibilityLabel(JarasLocalization.string(vertical ? "MIDI Preview pitch" : "MIDI Preview time"))
        return bar
    }
    func updateNSView(_ bar: NSScroller, context: Context) {
        context.coordinator.control = self
        let total = last-first
        let travel = max(0, total-visible)
        bar.isEnabled = travel > 0.000001
        bar.knobProportion = total > 0 ? min(1, visible/total) : 1
        bar.doubleValue = bar.isEnabled ? min(1, max(0, (position-first)/travel)) : 0
    }
    final class Coordinator: NSObject {
        var control: MIDIPreviewScrollBar
        init(_ control: MIDIPreviewScrollBar) { self.control = control }
        @objc func move(_ bar: NSScroller) {
            let next: Double
            switch bar.hitPart {
            case .decrementLine: next = control.position-control.step
            case .incrementLine: next = control.position+control.step
            case .decrementPage: next = control.position-control.visible
            case .incrementPage: next = control.position+control.visible
            default: next = control.first + bar.doubleValue * (control.last-control.first-control.visible)
            }
            control.changed(max(control.first, min(next, control.last-control.visible)))
        }
    }
}


struct DesktopRecordingPianoPreview: View {
    let show: ShowController
    @ObservedObject var visibility: MIDIPreviewVisibility
    var body: some View {
        RecordingPianoPreview(show: show, active: visibility.active)
    }
}

@MainActor final class RecordingPianoWindow: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var detached = false
    var visible: Bool { visibility.active }
    private var panel: NSWindow?
    let visibility = MIDIPreviewVisibility()
    func present(_ show: ShowController) {
        if panel == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 300),
                styleMask: [.titled,.closable,.miniaturizable,.resizable], backing: .buffered, defer: false)
            window.title = "MIDI Preview"
            window.contentMinSize = NSSize(width: 360, height: 200)
            window.isReleasedWhenClosed = false; window.delegate = self
            window.contentView = NSHostingView(rootView: DesktopRecordingPianoPreview(show: show, visibility: visibility).interfaceScaled())
            InterfaceScaling.shared.register(window)
            if !window.setFrameUsingName("CatLiveMIDIPreview") { window.center() }
            window.setFrameAutosaveName("CatLiveMIDIPreview")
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

/// Sheet Music opens in its own portrait window, like the MIDI Preview's detached window.
@MainActor final class SheetMusicWindow: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var visible = false
    private var panel: NSWindow?
    func toggle(_ show: ShowController) { if visible { hide() } else { present(show) } }
    func present(_ show: ShowController) {
        if panel == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 900),
                styleMask: [.titled,.closable,.miniaturizable,.resizable], backing: .buffered, defer: false)
            window.title = "Sheet Music"
            window.contentMinSize = NSSize(width: 360, height: 300)
            window.isReleasedWhenClosed = false; window.delegate = self
            window.contentView = NSHostingView(rootView: SheetMusicPanel(show: show).interfaceScaled())
            InterfaceScaling.shared.register(window)
            if !window.setFrameUsingName("CatLiveSheetMusic") { window.center() }
            window.setFrameAutosaveName("CatLiveSheetMusic")
            ProjectionWindow.followWorkspaceWindow(window, independent: true)
            panel = window
        }
        visible = true
        if let panel { ProjectionWindow.presentWorkspaceWindow(panel, activates: false) }
    }
    func hide() {
        panel?.orderOut(nil)
        if visible { visible = false }
    }
    func close() {
        panel?.delegate = nil; panel?.close(); panel = nil
        if visible { visible = false }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { hide(); return false }
}
#endif

/// The Sheet Music panel: the selected track's MIDI item as portrait sheets, with its own zoom.
struct SheetMusicPanel: View {
    @ObservedObject var show: ShowController
    @AppStorage("jaras.sheetMusic.zoom") private var zoom = 1.0
    private static let zoomRange = 0.24...3.6

    /// The item under the cursor, else the next one after it, else the last one before it.
    static func item(in song: Song?, track: UUID?, at cursor: Double) -> AudioClip? {
        guard let clips = song?.tracks.first(where: { $0.id == track })?.clips.filter({ $0.midi != nil && $0.duration > 0 }),
              !clips.isEmpty else { return nil }
        if let current = clips.filter({ $0.startTime <= cursor && cursor < $0.startTime + $0.duration }).max(by: { $0.startTime < $1.startTime }) {
            return current
        }
        return clips.filter { $0.startTime >= cursor }.min { $0.startTime < $1.startTime }
            ?? clips.max { $0.startTime < $1.startTime }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "music.note.list").foregroundStyle(JarasTheme.green)
                Text(verbatim: show.current?.tracks.first { $0.id == show.selectedTrackForActions }?.name ?? "—")
                    .font(.jarasSystem(size: 13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                zoomControl
            }
            .padding(.horizontal, 12).frame(height: 44)
            .foregroundStyle(Color.white)
            Divider()
            TimelinePlaybackLayer(show: show, minimumInterval: 1.0 / 30) { playback in
                let transport = show.timelinePlaybackTransport
                let playing = transport.playing || transport.paused == true
                let cursor = playing ? playback.mainPosition : transport.editPosition ?? transport.position
                let song = show.current
                SheetMusicView(song: song, clip: Self.item(in: song, track: show.selectedTrackForActions, at: cursor),
                               channel: 0, revision: show.projectRevision, zoom: zoom, cursor: cursor,
                               playing: transport.playing, seek: { time in
                    #if os(macOS)
                    let preference = TimelineEditPreferences.desktop
                    #else
                    let preference = TimelineEditPreferences.native
                    #endif
                    show.send(TimelineEditPreferences.seekCommand(preference), value: time)
                })
            }
        }
        .background(JarasTheme.panel)
    }

    /// Horizontal zoom: zooming out shows more sheets side by side.
    private var zoomControl: some View {
        #if os(iOS)
        let button: CGFloat = 36
        #else
        let button: CGFloat = 24
        #endif
        return HStack(spacing: 6) {
            Button { zoom = max(Self.zoomRange.lowerBound, zoom / 1.25) } label: {
                Image(systemName: "minus.magnifyingglass").frame(width: button, height: button).contentShape(Rectangle())
            }.accessibilityLabel("Afastar partitura")
            Slider(value: Binding(get: { log(zoom) }, set: { zoom = exp($0) }),
                   in: log(Self.zoomRange.lowerBound)...log(Self.zoomRange.upperBound))
                .frame(width: 120).accessibilityLabel("Zoom da partitura")
            Button { zoom = min(Self.zoomRange.upperBound, zoom * 1.25) } label: {
                Image(systemName: "plus.magnifyingglass").frame(width: button, height: button).contentShape(Rectangle())
            }.accessibilityLabel("Aproximar partitura")
        }
        .buttonStyle(.plain)
        .tint(JarasTheme.green)
    }
}

/// Tap position on macOS 13 and iPadOS 16 and later; older systems keep the ruler for seeking.
private struct MIDIStaffTap: ViewModifier {
    let action: (CGPoint) -> Void
    func body(content: Content) -> some View {
        if #available(macOS 13, iOS 16, *) { content.onTapGesture(coordinateSpace: .local) { action($0) } }
        else { content }
    }
}

struct SheetMusicView: View {
    let song: Song?
    let clip: AudioClip?
    let channel: Int
    let revision: UInt64
    var zoom: Double = 1
    var cursor: Double? = nil
    var playing = false
    var seek: ((Double) -> Void)? = nil
    @State private var measures: [Measure] = []
    @State private var generation = 0

    private struct Input: Hashable { let song, clip: UUID?; let channel: Int; let revision: UInt64 }
    private struct Measure {
        let number, beats, unit: Int
        let start, quarter, duration: Double
        var notes: [MIDIPlaybackNote] = []
        var score = MIDIScoreBar()
        var showsMeter = false
    }

    // Sheet music like Logic's page view: black on paper, portrait sheets on a grey desk.
    private static let gap: CGFloat = 12
    private static let paper = Color(red: 1, green: 0.996, blue: 0.97)
    private static let ink = Color.black
    private static let desk = Color(red: 0.76, green: 0.76, blue: 0.73)
    private static let clefWidth: CGFloat = 74
    private static let rulerHeight: CGFloat = 23

    private static func barWidth(_ bar: Measure, zoom: CGFloat) -> CGFloat {
        // A constant time scale: 7 staff spaces per quarter at the Piano Roll's default zoom.
        CGFloat(bar.duration / bar.quarter) * 7 * gap * zoom + (bar.showsMeter ? 2.4 * gap : 0) + 1.6 * gap
    }
    /// Where the bar's notes start and how wide they spread, after a meter change.
    private static func noteSpan(_ bar: Measure, width: CGFloat) -> (left: CGFloat, width: CGFloat) {
        let head = 1.3 * gap, left = 0.8 * gap + (bar.showsMeter ? 2.4 * gap : 0) + head / 2 + 0.4 * gap
        return (left, max(1, width - left - head / 2 - 0.8 * gap))
    }

    private struct Layout {
        var x: [CGFloat] = [], width: [CGFloat] = []
        var total: CGFloat = 0
    }
    private func layout(_ zoom: CGFloat) -> Layout {
        var result = Layout()
        for bar in measures {
            let width = Self.barWidth(bar, zoom: zoom)
            result.x.append(result.total); result.width.append(width); result.total += width
        }
        return result
    }
    /// Timeline seconds to the score's x, through the bar that holds them.
    private func position(of time: Double, in layout: Layout) -> (index: Int, x: CGFloat)? {
        guard let index = measures.lastIndex(where: { $0.start <= time + 1e-9 }),
              time <= measures[index].start + measures[index].duration + 1e-9 else { return nil }
        let bar = measures[index], span = Self.noteSpan(bar, width: layout.width[index])
        let fraction = min(1, max(0, (time - bar.start) / bar.duration))
        return (index, layout.x[index] + span.left + CGFloat(fraction) * span.width)
    }
    /// The ruler's x back to time, snapped to a sixteenth unless free.
    private func time(at x: CGFloat, in layout: Layout, free: Bool) -> Double? {
        guard !measures.isEmpty else { return nil }
        let index = layout.x.lastIndex(where: { $0 <= x }) ?? 0
        let bar = measures[index], span = Self.noteSpan(bar, width: layout.width[index])
        let fraction = Double(min(1, max(0, (x - layout.x[index] - span.left) / span.width)))
        let sixteenth = bar.quarter / 4
        let offset = free ? fraction * bar.duration : (fraction * bar.duration / sixteenth).rounded() * sixteenth
        return bar.start + min(bar.duration, offset)
    }

    /// Page view: bars wrap into systems justified to the width, like a printed sheet.
    private struct Row { var bars: [Int] = [], x: [CGFloat] = [], width: [CGFloat] = [] }
    private func rows(_ bars: Layout, available: CGFloat) -> [Row] {
        var result: [Row] = [], current = Row(), used: CGFloat = 0
        func close(last: Bool) {
            guard !current.bars.isEmpty else { return }
            let stretch = !last || used > available * 0.7 ? available / max(1, used) : 1
            var x: CGFloat = 0
            for index in current.bars {
                let width = bars.width[index] * stretch
                current.x.append(x); current.width.append(width); x += width
            }
            result.append(current); current = Row(); used = 0
        }
        for index in measures.indices {
            if !current.bars.isEmpty && used + bars.width[index] > available { close(last: false) }
            current.bars.append(index); used += bars.width[index]
        }
        close(last: true)
        return result
    }
    private func pagePosition(of time: Double, in rows: [Row], layout: Layout) -> (row: Int, x: CGFloat)? {
        guard let index = position(of: time, in: layout)?.index,
              let row = rows.firstIndex(where: { $0.bars.contains(index) }),
              let column = rows[row].bars.firstIndex(of: index) else { return nil }
        let bar = measures[index], width = rows[row].width[column], span = Self.noteSpan(bar, width: width)
        let fraction = min(1, max(0, (time - bar.start) / bar.duration))
        return (row, rows[row].x[column] + span.left + CGFloat(fraction) * span.width)
    }
    private func time(inRow row: Row, at x: CGFloat) -> Double? {
        guard let column = row.x.lastIndex(where: { $0 <= x }) else { return nil }
        let bar = measures[row.bars[column]], span = Self.noteSpan(bar, width: row.width[column])
        let fraction = Double(min(1, max(0, (x - row.x[column] - span.left) / span.width)))
        let sixteenth = bar.quarter / 4
        return bar.start + min(bar.duration, (fraction * bar.duration / sixteenth).rounded() * sixteenth)
    }

    // Page view: portrait 9:16 sheets, like Logic's. Systems wrap and justify inside the sheet,
    // and the horizontal zoom magnifies the sheets, so zooming out shows more of them side by side.
    private static let sheetWidth: CGFloat = 900, sheetHeight: CGFloat = 1600, sheetMargin: CGFloat = 60
    private static let sheetSpacing: CGFloat = 24

    @ViewBuilder
    private func pageScore(viewport: CGSize, zoom: CGFloat, above: CGFloat, band: CGFloat) -> some View {
        let natural = layout(1)
        let lines = rows(natural, available: Self.sheetWidth - 2 * Self.sheetMargin - Self.clefWidth)
        let perSheet = max(1, Int((Self.sheetHeight - 2 * Self.sheetMargin) / band))
        let sheets = stride(from: 0, to: lines.count, by: perSheet).map { Array(lines[$0..<min(lines.count, $0 + perSheet)]) }
        #if os(iOS)
        // Touch scrolls only vertically: a sheet never gets wider than the panel.
        let scale = min(0.6 * zoom, max(0.05, (viewport.width - 2 * Self.sheetSpacing) / Self.sheetWidth))
        let axes: Axis.Set = .vertical
        #else
        let scale = 0.6 * zoom
        let axes: Axis.Set = [.vertical, .horizontal]
        #endif
        let width = Self.sheetWidth * scale, height = Self.sheetHeight * scale
        let columns = max(1, Int((viewport.width - Self.sheetSpacing) / (width + Self.sheetSpacing)))
        let needle = cursor.flatMap { pagePosition(of: $0, in: lines, layout: natural) }
        ScrollViewReader { reader in
            ScrollView(axes) {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(width), spacing: Self.sheetSpacing), count: columns),
                          spacing: Self.sheetSpacing) {
                    ForEach(sheets.indices, id: \.self) { sheet in
                        SheetView(measures: measures, systems: sheets[sheet], first: sheet * perSheet, generation: generation,
                                  scale: scale, top: above, band: band)
                            .equatable()
                            .frame(width: width, height: height)
                            .overlay(alignment: .topLeading) {
                                if let needle, needle.row / perSheet == sheet {
                                    let y = Self.sheetMargin + CGFloat(needle.row % perSheet) * band
                                    Rectangle().fill(JarasTheme.green).frame(width: 1.5, height: band * scale)
                                        .offset(x: (Self.sheetMargin + Self.clefWidth + needle.x) * scale - 0.75, y: y * scale)
                                        .allowsHitTesting(false)
                                }
                            }
                            .shadow(color: .black.opacity(0.25), radius: 4, y: 1)
                            .modifier(MIDIStaffTap { point in
                                let x = point.x / scale - Self.sheetMargin - Self.clefWidth
                                let system = Int(floor((point.y / scale - Self.sheetMargin) / band))
                                guard let seek, x >= 0, system >= 0, system < sheets[sheet].count,
                                      let time = time(inRow: sheets[sheet][system], at: x) else { return }
                                seek(time)
                            })
                            .id(sheet)
                    }
                }
                .padding(Self.sheetSpacing)
                .frame(minWidth: viewport.width, alignment: .center)
            }
            .onChange(of: needle.map { $0.row / perSheet }) { sheet in
                guard playing, let sheet else { return }
                var instant = Transaction(); instant.disablesAnimations = true
                withTransaction(instant) { reader.scrollTo(sheet, anchor: .top) }
            }
        }
        .background(Self.desk)
    }

    /// One sheet drawn whole at the zoom's scale; it redraws only when the score or the zoom changes.
    private struct SheetView: View, Equatable {
        let measures: [Measure]
        let systems: [Row]
        let first, generation: Int
        let scale, top, band: CGFloat
        static func == (a: SheetView, b: SheetView) -> Bool {
            a.generation == b.generation && a.first == b.first && a.scale == b.scale && a.top == b.top && a.band == b.band
                && a.systems.count == b.systems.count
        }
        var body: some View {
            Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(SheetMusicView.paper))
                var page = context
                page.scaleBy(x: scale, y: scale)
                for (index, system) in systems.enumerated() {
                    let y = SheetMusicView.sheetMargin + CGFloat(index) * band
                    var header = page
                    header.translateBy(x: SheetMusicView.sheetMargin, y: y)
                    SheetMusicView.drawHeader(header, size: CGSize(width: SheetMusicView.clefWidth, height: band), top: top,
                                             meter: first + index == 0 ? measures.first.map { ($0.beats, $0.unit) } : nil)
                    for (column, bar) in system.bars.enumerated() {
                        var context = page
                        context.translateBy(x: SheetMusicView.sheetMargin + SheetMusicView.clefWidth + system.x[column], y: y)
                        SheetMusicView.draw(measures[bar], context, size: CGSize(width: system.width[column], height: band),
                                           top: top, numbered: column == 0)
                    }
                }
            }
        }
    }

    var body: some View {
        GeometryReader { viewport in
            if measures.isEmpty {
                Text("Nenhum item MIDI na pista selecionada").font(.jarasCaption).foregroundStyle(Color.white.opacity(0.7))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let range = measures.reduce(into: (low: 0, high: 8)) { range, bar in
                    range.low = min(range.low, bar.score.lowStep); range.high = max(range.high, bar.score.highStep)
                }
                let half = Self.gap / 2
                // Room above and below the staff for ledger notes, stems and beams.
                let above = CGFloat(max(0, range.high - 8)) * half + 4.5 * Self.gap
                let below = CGFloat(max(0, -range.low)) * half + 4.5 * Self.gap
                pageScore(viewport: viewport.size, zoom: CGFloat(min(3.6, max(0.24, zoom))), above: above,
                          band: above + 4 * Self.gap + below)
            }
        }
        .background(Self.desk)
        .accessibilityLabel("Sheet Music")
        .task(id: Input(song: song?.id, clip: clip?.id, channel: channel, revision: revision)) { buildMeasures() }
    }

    private func buildMeasures() {
        guard let song, var clip, clip.midi != nil, clip.duration > 0 else { measures = []; generation += 1; return }
        let end = clip.startTime + clip.duration
        let sections = song.tempoSections(until: end)
        clip.muted = false; clip.gain = 1; clip.fadeIn = nil; clip.fadeOut = nil
        let notes = song.midiPlaybackNotes(in: clip).filter { channel == 0 || $0.channel == channel }
        var nextNote = 0, nextNumber = 1
        var carried: [MIDIPlaybackNote] = []
        var result: [Measure] = []
        for section in sections {
            let bar = section.barSeconds
            let count = max(1, Int(ceil((section.end - section.start) / bar - 1e-9)))
            defer { nextNumber += count }
            let first = max(0, Int(floor((clip.startTime - section.start) / bar)))
            guard first < count else { continue }
            for index in first..<count {
                let start = section.start + Double(index) * bar, limit = min(section.end, start + bar)
                guard start < end, limit > clip.startTime else { continue }
                var measure = Measure(number: nextNumber + index, beats: section.beats, unit: section.unit,
                    start: start, quarter: 60 / section.bpm, duration: limit - start)
                // Notes still sounding from the previous bar continue here, tied.
                measure.notes = carried.filter { $0.end > start + 1e-9 }
                while nextNote < notes.count && notes[nextNote].start < limit - 1e-9 {
                    measure.notes.append(notes[nextNote])
                    nextNote += 1
                }
                carried = measure.notes.filter { $0.end > limit + 1e-9 }
                measure.score = MIDIScoreBar(notes: measure.notes, start: start, duration: limit - start, quarter: 60 / section.bpm)
                measure.showsMeter = result.last.map { $0.beats != section.beats || $0.unit != section.unit } ?? false
                result.append(measure)
            }
        }
        measures = result
        generation += 1
    }

    private static func line(_ context: GraphicsContext, _ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat, width: CGFloat = 1) {
        var path = Path()
        path.move(to: CGPoint(x: x1, y: y1)); path.addLine(to: CGPoint(x: x2, y: y2))
        context.stroke(path, with: .color(ink), lineWidth: width)
    }

    private static func drawHeader(_ context: GraphicsContext, size: CGSize, top: CGFloat, meter: (Int, Int)?) {
        for i in 0..<5 { line(context, 4, top + CGFloat(i) * gap, size.width, top + CGFloat(i) * gap) }
        line(context, 4, top, 4, top + 4 * gap)
        context.draw(Text("𝄞").font(.system(size: 5.4 * gap)).foregroundColor(ink), at: CGPoint(x: 24, y: top + 1.85 * gap))
        if let (beats, unit) = meter {
            let digits = Font.system(size: 2.3 * gap, weight: .heavy, design: .serif)
            context.draw(Text(String(beats)).font(digits).foregroundColor(ink), at: CGPoint(x: 55, y: top + gap))
            context.draw(Text(String(unit)).font(digits).foregroundColor(ink), at: CGPoint(x: 55, y: top + 3 * gap))
        }
    }

    private static func draw(_ bar: Measure, _ context: GraphicsContext, size: CGSize, top: CGFloat, numbered: Bool) {
        let g = gap, half = g / 2, bottom = top + 4 * g
        let headWidth = 1.3 * g, headHeight = 0.9 * g
        for i in 0..<5 { line(context, 0, top + CGFloat(i) * g, size.width, top + CGFloat(i) * g) }
        line(context, size.width - 0.5, top, size.width - 0.5, bottom)
        // Like Logic, the staff numbers every fourth bar (or each system); the ruler numbers them all.
        if numbered {
            context.draw(Text(String(bar.number)).font(.system(size: 15, design: .serif)).foregroundColor(ink),
                at: CGPoint(x: 3, y: top - 2.2 * g), anchor: .leading)
        }
        let left = 0.8 * g
        if bar.showsMeter {
            let digits = Font.system(size: 2.3 * g, weight: .heavy, design: .serif)
            context.draw(Text(String(bar.beats)).font(digits).foregroundColor(ink), at: CGPoint(x: left + 0.6 * g, y: top + g))
            context.draw(Text(String(bar.unit)).font(digits).foregroundColor(ink), at: CGPoint(x: left + 0.6 * g, y: top + 3 * g))
        }
        let score = bar.score
        let (noteLeft, noteWidth) = noteSpan(bar, width: size.width)
        func x(_ position: Int) -> CGFloat { noteLeft + CGFloat(position) / CGFloat(score.length) * noteWidth }
        func y(_ step: Int) -> CGFloat { bottom - CGFloat(step) * half }
        func fill(_ path: Path) { context.fill(path, with: .color(ink)) }
        func head(_ cx: CGFloat, _ cy: CGFloat, hollow: Bool) {
            let place = CGAffineTransform(translationX: cx, y: cy).rotated(by: -0.35)
            fill(Path(ellipseIn: CGRect(x: -headWidth / 2, y: -headHeight / 2, width: headWidth, height: headHeight)).applying(place))
            if hollow {
                let hole = CGAffineTransform(translationX: cx, y: cy).rotated(by: -0.55)
                context.fill(Path(ellipseIn: CGRect(x: -headWidth * 0.3, y: -headHeight * 0.2, width: headWidth * 0.6, height: headHeight * 0.4)).applying(hole),
                    with: .color(paper))
            }
        }
        // Rests.
        for piece in score.pieces where piece.rest {
            let center = piece.wholeBar ? size.width / 2 : x(piece.start) + 0.2 * g
            drawRest(context, piece.wholeBar ? 16 : piece.length, x: center, top: top)
        }
        // Stems and beams.
        let stems = score.stems(x: x, y: y, headWidth: headWidth, gap: g)
        for piece in score.pieces.indices where !score.pieces[piece].rest {
            let p = score.pieces[piece], px = x(p.start)
            let up = stems[piece]?.up ?? (p.meanStep < 4)
            // Heads, a second apart, sit on the other side of the stem.
            let offsets = p.headOffsets(up: up)
            for (index, note) in p.notes.enumerated() {
                let hx = px + offsets[index] * headWidth, hy = y(note.step)
                if note.step <= -2 { for ledger in stride(from: -2, through: note.step, by: -2) { line(context, hx - 0.95 * g, y(ledger), hx + 0.95 * g, y(ledger)) } }
                if note.step >= 10 { for ledger in stride(from: 10, through: note.step, by: 2) { line(context, hx - 0.95 * g, y(ledger), hx + 0.95 * g, y(ledger)) } }
                head(hx, hy, hollow: p.length >= 8)
                if let accidental = note.shown {
                    let column = CGFloat(p.accidentalColumn(index))
                    let glyph = accidental > 0 ? "♯" : accidental < 0 ? "♭" : "♮"
                    context.draw(Text(glyph).font(.system(size: 2.1 * g)).foregroundColor(ink),
                        at: CGPoint(x: px - headWidth / 2 - 0.55 * g - column * 0.95 * g, y: hy - (accidental < 0 ? 0.35 * g : 0)))
                }
                if [3, 6, 12].contains(p.length) {
                    let dotY = note.step % 2 == 0 ? hy - half : hy
                    fill(Path(ellipseIn: CGRect(x: px + headWidth * (offsets.max() ?? 0) + headWidth / 2 + 0.3 * g, y: dotY - 0.17 * g, width: 0.34 * g, height: 0.34 * g)))
                }
            }
            // Ties, drawn away from the stem, to the next piece of the same notes or the bar line.
            if p.tieOut {
                let target = score.tieTarget(piece).map { x($0) - headWidth * 0.5 } ?? size.width
                for note in p.notes { drawTie(context, from: px + headWidth * 0.5, to: target, y: y(note.step), below: up, gap: g) }
            }
            if p.tieIn && score.tieSource(piece) == nil {
                for note in p.notes { drawTie(context, from: 0, to: px - headWidth * 0.5, y: y(note.step), below: up, gap: g) }
            }
            guard let stem = stems[piece] else { continue }
            line(context, stem.x, stem.from, stem.x, stem.to, width: 1.2)
            if stem.flags > 0 {
                let direction: CGFloat = stem.up ? 1 : -1
                for flag in 0..<stem.flags {
                    let start = stem.to + direction * CGFloat(flag) * 0.8 * g
                    var path = Path()
                    path.move(to: CGPoint(x: stem.x, y: start))
                    path.addQuadCurve(to: CGPoint(x: stem.x + 0.9 * g, y: start + direction * 2.2 * g),
                                      control: CGPoint(x: stem.x + 1.3 * g, y: start + direction * 0.9 * g))
                    context.stroke(path, with: .color(ink), lineWidth: 0.28 * g)
                }
            }
        }
        for beam in score.beams(stems: stems) {
            let thickness = 0.5 * g, direction: CGFloat = beam.up ? 1 : -1
            var path = Path()
            path.move(to: CGPoint(x: beam.x1, y: beam.y1)); path.addLine(to: CGPoint(x: beam.x2, y: beam.y2))
            path.addLine(to: CGPoint(x: beam.x2, y: beam.y2 + direction * thickness))
            path.addLine(to: CGPoint(x: beam.x1, y: beam.y1 + direction * thickness)); path.closeSubpath()
            fill(path)
        }
    }

    private static func drawTie(_ context: GraphicsContext, from x1: CGFloat, to x2: CGFloat, y: CGFloat, below: Bool, gap: CGFloat) {
        guard x2 > x1 + 2 else { return }
        let direction: CGFloat = below ? 1 : -1, base = y + direction * 0.55 * gap
        let lift = direction * min(0.9 * gap, 0.15 * (x2 - x1) + 0.3 * gap)
        var path = Path()
        path.move(to: CGPoint(x: x1, y: base))
        path.addQuadCurve(to: CGPoint(x: x2, y: base), control: CGPoint(x: (x1 + x2) / 2, y: base + lift * 1.6))
        path.addQuadCurve(to: CGPoint(x: x1, y: base), control: CGPoint(x: (x1 + x2) / 2, y: base + lift * 1.25))
        context.fill(path, with: .color(ink))
    }

    /// Rest symbols drawn on the staff, by length in sixteenths (16 is also the whole-bar rest).
    private static func drawRest(_ context: GraphicsContext, _ length: Int, x: CGFloat, top: CGFloat) {
        let g = gap
        func fill(_ path: Path) { context.fill(path, with: .color(ink)) }
        func dot(_ cx: CGFloat, _ cy: CGFloat, _ r: CGFloat) { fill(Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r))) }
        switch length {
        case 12, 16:
            fill(Path(CGRect(x: x - 0.6 * g, y: top + g, width: 1.2 * g, height: 0.5 * g)))
            if length == 12 { dot(x + 1.1 * g, top + 1.5 * g, 0.17 * g) }
        case 8:
            fill(Path(CGRect(x: x - 0.6 * g, y: top + 1.5 * g, width: 1.2 * g, height: 0.5 * g)))
        case 4, 6:
            var path = Path()
            path.move(to: CGPoint(x: x - 0.25 * g, y: top + 0.45 * g))
            path.addLine(to: CGPoint(x: x + 0.45 * g, y: top + 1.3 * g))
            path.addLine(to: CGPoint(x: x - 0.25 * g, y: top + 2.1 * g))
            path.addLine(to: CGPoint(x: x + 0.4 * g, y: top + 2.9 * g))
            path.addQuadCurve(to: CGPoint(x: x - 0.05 * g, y: top + 3.55 * g), control: CGPoint(x: x - 0.55 * g, y: top + 2.85 * g))
            context.stroke(path, with: .color(ink), style: StrokeStyle(lineWidth: 0.3 * g, lineCap: .round, lineJoin: .round))
            if length == 6 { dot(x + 0.9 * g, top + 1.5 * g, 0.17 * g) }
        default:
            // Eighth (2, 3) and sixteenth (1) rests: a slanted stem with one or two hooks.
            let hooks = length == 1 ? 2 : 1
            line(context, x + 0.45 * g, top + 1.45 * g, x - 0.1 * g, top + (hooks == 2 ? 3.6 : 3.05) * g, width: 0.16 * g)
            for hook in 0..<hooks {
                let hy = top + (1.6 + CGFloat(hook)) * g, hx = x + 0.45 * g - CGFloat(hook) * 0.36 * g
                dot(hx - 0.7 * g, hy, 0.24 * g)
                var path = Path()
                path.move(to: CGPoint(x: hx - 0.7 * g, y: hy + 0.1 * g))
                path.addQuadCurve(to: CGPoint(x: hx, y: hy - 0.15 * g), control: CGPoint(x: hx - 0.3 * g, y: hy + 0.3 * g))
                context.stroke(path, with: .color(ink), lineWidth: 0.14 * g)
            }
            if length == 3 { dot(x + 0.95 * g, top + 1.5 * g, 0.17 * g) }
        }
    }
}

/// One bar of the score, engraved from MIDI notes: durations quantised to sixteenths,
/// chords that start together share a stem, long values are split into tied pieces,
/// gaps become rests and accidentals follow C major spelling (C#, Eb, F#, G#, Bb).
struct MIDIScoreBar {
    struct Note { var step: Int; var shown: Int? }
    struct Piece {
        var start: Int, length: Int
        var notes: [Note] = []
        var tieIn = false, tieOut = false, wholeBar = false
        var rest: Bool { notes.isEmpty }
        var meanStep: Double { notes.isEmpty ? 4 : Double(notes.map(\.step).reduce(0, +)) / Double(notes.count) }
        /// 0 for heads on the normal side, ±1 for the upper/lower head of a second.
        func headOffsets(up: Bool) -> [CGFloat] {
            var offsets = Array(repeating: CGFloat(0), count: notes.count)
            if up {
                for i in notes.indices.dropFirst() where notes[i].step - notes[i - 1].step == 1 && offsets[i - 1] == 0 { offsets[i] = 1 }
            } else {
                for i in notes.indices.reversed().dropFirst() where notes[i + 1].step - notes[i].step == 1 && offsets[i + 1] == 0 { offsets[i] = -1 }
            }
            return offsets
        }
        func accidentalColumn(_ index: Int) -> Int {
            notes[..<index].filter { $0.shown != nil }.count % 2
        }
    }
    struct Stem { var x, from, to: CGFloat; var up: Bool; var flags: Int }
    struct Beam { var x1, y1, x2, y2: CGFloat; var up: Bool }

    static let spelling: [(degree: Int, accidental: Int)] = [(0, 0), (0, 1), (1, 0), (2, -1), (2, 0), (3, 0), (3, 1), (4, 0), (4, 1), (5, 0), (6, -1), (6, 0)]
    static let values = [16, 12, 8, 6, 4, 3, 2, 1]
    static func step(_ pitch: Int) -> Int { pitch / 12 * 7 + spelling[pitch % 12].degree - 37 }

    var pieces: [Piece] = []
    var length = 16
    var lowStep = 0, highStep = 8
    /// Beamed runs of piece indices and, for each, the number of beams per piece.
    var beamGroups: [[Int]] = []

    init() {}

    init(notes: [MIDIPlaybackNote], start: Double, duration: Double, quarter: Double) {
        let sixteenth = quarter / 4, end = start + duration
        length = max(1, Int((duration / sixteenth).rounded()))
        var groups: [Int: (pitches: Set<Int>, tieIn: Bool, tieOut: Bool)] = [:]
        for note in notes {
            let s = max(note.start, start), e = min(note.end, end)
            let continues = note.start < start - 1e-9
            if continues && e - s < sixteenth / 2 { continue }
            let first = min(length - 1, max(0, Int(((s - start) / sixteenth).rounded())))
            let last = min(length, max(first + 1, Int(((e - start) / sixteenth).rounded())))
            var group = groups[first * 1024 + last] ?? ([], false, false)
            group.pitches.insert(note.pitch)
            if continues { group.tieIn = true }
            if note.end - end >= sixteenth / 2 { group.tieOut = true }
            groups[first * 1024 + last] = group
        }
        if groups.isEmpty {
            pieces = [Piece(start: 0, length: length, wholeBar: true)]
            return
        }
        var cursor = 0
        var accidentals: [Int: Int] = [:]
        func rests(to target: Int) {
            for value in Self.split(target - cursor) { pieces.append(Piece(start: cursor, length: value)); cursor += value }
        }
        for key in groups.keys.sorted() {
            let first = key / 1024, last = key % 1024, group = groups[key]!
            if first > cursor { rests(to: first) }
            var position = first
            let parts = Self.split(last - first)
            for (index, part) in parts.enumerated() {
                var piece = Piece(start: position, length: part)
                piece.tieIn = index > 0 || group.tieIn
                piece.tieOut = index < parts.count - 1 || group.tieOut
                piece.notes = group.pitches.sorted().map { pitch in
                    let step = Self.step(pitch), accidental = Self.spelling[pitch % 12].accidental
                    var shown: Int?
                    if (accidentals[step] ?? 0) != accidental {
                        if !piece.tieIn { shown = accidental }
                        accidentals[step] = accidental
                    }
                    return Note(step: step, shown: shown)
                }
                lowStep = min(lowStep, piece.notes.first?.step ?? 0)
                highStep = max(highStep, piece.notes.last?.step ?? 8)
                pieces.append(piece)
                position += part
            }
            cursor = max(cursor, last)
        }
        if cursor < length { rests(to: length) }
        // Eighths and sixteenths inside one beat are beamed together.
        var run: [Int] = []
        func flush() { if run.count > 1 { beamGroups.append(run) }; run = [] }
        for (index, piece) in pieces.enumerated() {
            let beamable = !piece.rest && piece.length <= 3 && piece.start / 4 == (piece.start + piece.length - 1) / 4
            if beamable, let previous = run.last, pieces[previous].start + pieces[previous].length == piece.start,
               pieces[previous].start / 4 == piece.start / 4 {
                run.append(index)
            } else {
                flush()
                if beamable { run = [index] }
            }
        }
        flush()
    }

    static func split(_ length: Int) -> [Int] {
        var left = length, result: [Int] = []
        while left > 0, let value = values.first(where: { $0 <= left }) { result.append(value); left -= value }
        return result
    }

    func tieTarget(_ index: Int) -> Int? {
        let piece = pieces[index]
        return pieces.indices.first { other in
            other > index && pieces[other].start == piece.start + piece.length && pieces[other].tieIn &&
                pieces[other].notes.map(\.step) == piece.notes.map(\.step)
        }.map { pieces[$0].start }
    }

    func tieSource(_ index: Int) -> Int? {
        let piece = pieces[index]
        return pieces.indices.first { other in
            other < index && pieces[other].start + pieces[other].length == piece.start && pieces[other].tieOut &&
                pieces[other].notes.map(\.step) == piece.notes.map(\.step)
        }
    }

    /// Stems of every note piece shorter than a whole note; beamed runs share a direction
    /// and end on one sloped beam that clears every stem by at least 2.5 spaces.
    func stems(x: (Int) -> CGFloat, y: (Int) -> CGFloat, headWidth: CGFloat, gap: CGFloat) -> [Int: Stem] {
        var result: [Int: Stem] = [:]
        func stem(_ index: Int, up: Bool) -> Stem {
            let piece = pieces[index], px = x(piece.start)
            let low = y(piece.notes.first!.step), high = y(piece.notes.last!.step)
            let sx = up ? px + headWidth / 2 - 0.6 : px - headWidth / 2 + 0.6
            return Stem(x: sx, from: up ? low : high, to: up ? high - 3.5 * gap : low + 3.5 * gap, up: up,
                        flags: piece.length == 1 ? 2 : piece.length <= 3 ? 1 : 0)
        }
        let beamed = Set(beamGroups.joined())
        for index in pieces.indices where !pieces[index].rest && pieces[index].length < 16 && !beamed.contains(index) {
            result[index] = stem(index, up: pieces[index].meanStep < 4)
        }
        for group in beamGroups {
            let steps = group.flatMap { pieces[$0].notes.map(\.step) }
            let up = Double(steps.reduce(0, +)) / Double(steps.count) < 4
            var run = group.map { stem($0, up: up) }
            let first = run.first!, last = run.last!
            let span = max(1, last.x - first.x)
            let slope = max(-gap, min(gap, last.to - first.to)) / span
            // Shift the beam so it clears the most extreme note.
            var offset: CGFloat = up ? .greatestFiniteMagnitude : -.greatestFiniteMagnitude
            for s in run {
                let line = first.to + slope * (s.x - first.x)
                let needed = up ? min(s.to, s.from - 2.5 * gap) - line : max(s.to, s.from + 2.5 * gap) - line
                offset = up ? min(offset, needed) : max(offset, needed)
            }
            for i in run.indices {
                run[i].to = first.to + offset + slope * (run[i].x - first.x)
                run[i].flags = 0
                result[group[i]] = run[i]
            }
        }
        return result
    }

    func beams(stems: [Int: Stem]) -> [Beam] {
        var result: [Beam] = []
        for group in beamGroups {
            guard let first = stems[group.first!], let last = stems[group.last!] else { continue }
            let slope = (last.to - first.to) / max(1, last.x - first.x)
            func beamY(_ x: CGFloat, level: Int) -> CGFloat {
                first.to + slope * (x - first.x) + (first.up ? 1 : -1) * CGFloat(level) * 0.8 * 12
            }
            result.append(Beam(x1: first.x, y1: first.to, x2: last.x, y2: last.to, up: first.up))
            // Second beam between sixteenths, or a short stub for a lone one.
            for (position, index) in group.enumerated() where pieces[index].length == 1 {
                guard let s = stems[index] else { continue }
                let next = position + 1 < group.count ? group[position + 1] : nil
                let previous = position > 0 ? group[position - 1] : nil
                if let next, pieces[next].length == 1, let n = stems[next] {
                    result.append(Beam(x1: s.x, y1: beamY(s.x, level: 1), x2: n.x, y2: beamY(n.x, level: 1), up: s.up))
                } else if let previous, pieces[previous].length == 1 {
                    continue
                } else {
                    let x2 = next != nil ? s.x + 12 : s.x - 12
                    result.append(Beam(x1: min(s.x, x2), y1: beamY(min(s.x, x2), level: 1), x2: max(s.x, x2), y2: beamY(max(s.x, x2), level: 1), up: s.up))
                }
            }
        }
        return result
    }
}

private enum MIDIPianoLimits {
    static let zoom = 24.0...360.0
    static let height = 2.0...42.0
    /// The thinnest note height still shows the 88 piano keys in the visible
    /// key area. Taller viewports keep the previous 10-point floor.
    static func height(fitting viewport: CGFloat) -> ClosedRange<Double> {
        let fit = viewport > 0 ? Double(viewport) / 88 : 10
        return min(10, max(height.lowerBound, fit))...height.upperBound
    }
    static func noteInset(_ keyHeight: CGFloat) -> CGFloat { keyHeight >= 6 ? 1 : 0 }
    /// Rows from C8 (108) down to A0 (21), counted from the top of the grid.
    static let pianoRows = Double(127 - 108)...Double(127 - 21 + 1)
    /// Once at least 88 rows are visible, the whole piano range stays on screen.
    static func topRow(_ top: Double, visibleRows: Double) -> Double {
        var top = top
        if visibleRows >= Double(pianoRows.upperBound - pianoRows.lowerBound) - 0.01 {
            top = min(top, pianoRows.lowerBound)
            top = max(top, pianoRows.upperBound - visibleRows)
        }
        return min(max(0, 128 - visibleRows), max(0, top))
    }
}

/// Each MIDI note gets its own random-looking color, stable across redraws
/// and identical on Mac, iPad and Windows: FNV-1a over the id's lowercase
/// hex digits picks the hue.
/// Each pitch keeps one colour: every G3 has the same colour, wherever it is.
/// The golden angle (137°) keeps neighbouring pitches apart on the colour wheel.
enum MIDINoteColor {
    static func hue(pitch: Int) -> Double { Double((max(0, pitch) * 137) % 360) / 360 }
    static let saturation = 0.62, brightness = 0.92
    static func color(pitch: Int) -> Color { Color(hue: hue(pitch: pitch), saturation: saturation, brightness: brightness) }
    #if os(macOS)
    static func nsColor(pitch: Int) -> NSColor {
        NSColor(hue: hue(pitch: pitch), saturation: saturation, brightness: brightness, alpha: 1)
    }
    #endif
}

/// Pitch under the pointer in the piano roll or preview. Only the toolbar
/// display observes it, so hovering never re-renders the editor.
final class MIDIHoverNote: ObservableObject {
    @Published private(set) var pitch: Int?
    func set(_ value: Int?) { if pitch != value { pitch = value } }
    private static let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    static func name(_ pitch: Int) -> String { names[pitch % 12] + "\(pitch / 12 - 1)" }
}

struct MIDIHoverNoteDisplay: View {
    static let width: CGFloat = 96
    @ObservedObject var hover: MIDIHoverNote
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "pianokeys").font(.jarasSystem(size: 11, weight: .semibold))
                .foregroundStyle(JarasTheme.secondary)
            Text(verbatim: hover.pitch.map(MIDIHoverNote.name) ?? "—")
                .font(.jarasSystem(size: 13, weight: .semibold)).monospacedDigit()
                .foregroundStyle(JarasTheme.green).frame(width: 34, alignment: .leading)
            Text(verbatim: hover.pitch.map { "\($0)" } ?? "")
                .font(.jarasSystem(size: 11, weight: .medium)).monospacedDigit()
                .foregroundStyle(JarasTheme.secondary).frame(width: 24, alignment: .trailing)
        }
        .frame(width: Self.width, height: 24)
        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.white.opacity(0.08)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Nota sob o mouse")
        .accessibilityValue(Text(verbatim: hover.pitch.map(MIDIHoverNote.name) ?? "—"))
    }
}

private struct MIDIToolbarControlsWidth: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
private struct MIDIToolbarScrollWidth: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Visible key area of the editor's piano roll or preview, published only
/// when it changes so the height controls can reach the 88-key fit.
final class MIDIPianoKeyFit: ObservableObject {
    @Published private(set) var viewport: CGFloat = 0
    private var reported: CGFloat = 0
    func report(_ value: CGFloat) {
        guard value > 0, abs(value - reported) >= 0.5 else { return }
        reported = value
        DispatchQueue.main.async { [weak self] in
            guard let self, self.viewport != self.reported else { return }
            self.viewport = self.reported
        }
    }
}

/// Piano keyboard drawn like a real one: white keys share each octave in
/// real proportions (C–E over five rows, F–B over seven) and the shorter
/// black keys sit on top of them, aligned with their note rows.
enum MIDIPianoKeyboard {
    static let blackDepth: CGFloat = 0.62
    static func isBlack(_ pitch: Int) -> Bool { [1, 3, 6, 8, 10].contains(pitch % 12) }
    struct Key { let pitch: Int; let rect: CGRect }
    /// `rowTop` gives the top of a pitch's note row in a flipped space.
    static func keys(pitches: ClosedRange<Int>, keyHeight h: CGFloat, x: CGFloat, width: CGFloat,
                     rowTop: (Int) -> CGFloat) -> (white: [Key], black: [Key]) {
        let range = max(0, pitches.lowerBound - 2)...min(127, pitches.upperBound + 2)
        var white: [Key] = [], black: [Key] = []
        for pitch in range {
            if isBlack(pitch) {
                black.append(Key(pitch: pitch, rect: CGRect(x: x, y: rowTop(pitch), width: width * blackDepth, height: h)))
                continue
            }
            let tone = pitch % 12, cBottom = rowTop(pitch - tone) + h
            let size: CGFloat, bottom: CGFloat
            if tone <= 4 { size = 5 * h / 3; bottom = cBottom - CGFloat(tone / 2) * size }
            else { size = 7 * h / 4; bottom = cBottom - 5 * h - CGFloat((tone - 5) / 2) * size }
            white.append(Key(pitch: pitch, rect: CGRect(x: x, y: bottom - size, width: width, height: size)))
        }
        return (white, black)
    }
    static func showsLabels(keyHeight: CGFloat) -> Bool { 12 * keyHeight >= 14 }
    /// SwiftUI drawing used by the preview on Mac and iPad.
    static func draw(in context: inout GraphicsContext, pitches: ClosedRange<Int>, keyHeight: CGFloat,
                     width: CGFloat = 40, lit: Set<Int> = [], rowTop: (Int) -> CGFloat) {
        let piano = keys(pitches: pitches, keyHeight: keyHeight, x: 0, width: width, rowTop: rowTop)
        let separator = min(1, max(0.5, keyHeight / 4))
        for key in piano.white {
            context.fill(Path(key.rect), with: .color(lit.contains(key.pitch) ? JarasTheme.green : Color(white: 0.82)))
            context.fill(Path(CGRect(x: key.rect.minX, y: key.rect.minY, width: key.rect.width, height: separator)),
                         with: .color(Color(white: 0.35)))
        }
        for key in piano.black {
            context.fill(Path(roundedRect: key.rect, cornerRadius: min(2, keyHeight / 4)),
                         with: .color(lit.contains(key.pitch) ? JarasTheme.green.opacity(0.7) : Color(white: 0.08)))
        }
        guard showsLabels(keyHeight: keyHeight) else { return }
        for key in piano.white where key.pitch % 12 == 0 {
            context.draw(Text(verbatim: "C\(key.pitch/12-1)").font(.system(size: keyHeight >= 5 ? 9 : 7)).foregroundColor(.black),
                         at: CGPoint(x: width - 1, y: key.rect.midY), anchor: .trailing)
        }
    }
    /// Past the black keys' depth a row belongs to the neighbouring white key.
    static func pitch(at point: CGPoint, row: Int, keyHeight: CGFloat, width: CGFloat, rowTop: (Int) -> CGFloat) -> Int {
        guard isBlack(row), point.x >= width * blackDepth else { return row }
        let piano = keys(pitches: max(0, row - 1)...min(127, row + 1), keyHeight: keyHeight, x: 0, width: width, rowTop: rowTop)
        return piano.white.first { $0.pitch != row && $0.rect.minY <= point.y && point.y < $0.rect.maxY }?.pitch ?? row
    }
}

private struct MIDIEditor: View {
    let show: ShowController
    @ObservedObject private var projectPresentation: ShowProjectPresentation
    let project: UUID
    let item: UUID?
    let updateTitle: ((String) -> Void)?
    let cursor: Double
    let previewEditable: Bool
    let close: () -> Void
    let detached: Bool
    let toggleDock: (() -> Void)?
    let preview: ((MIDIPreviewEditorControls) -> AnyView)?
    private let sharedViewport: Binding<MIDIPianoViewport>?
    @State private var localViewport = MIDIPianoViewport()
    @StateObject private var keyFit = MIDIPianoKeyFit()
    // Held, not observed: only MIDIHoverNoteDisplay follows the pointer.
    @State private var hoverNote = MIDIHoverNote()
    @State private var toolbarWidths = CGSize.zero
    @AppStorage("jaras.midiEditor.snapEnabled") private var snapEnabled = true
    init(show: ShowController, project: UUID, item: UUID?, cursor: Double = 0,
         previewEditable: Bool = false, updateTitle: ((String) -> Void)? = nil, close: @escaping () -> Void,
         viewport: Binding<MIDIPianoViewport>? = nil, detached: Bool = false, toggleDock: (() -> Void)? = nil,
         preview: ((MIDIPreviewEditorControls) -> AnyView)? = nil) {
        self.show = show
        _projectPresentation = ObservedObject(wrappedValue: show.projectPresentation)
        self.project = project
        self.item = item
        self.updateTitle = updateTitle
        self.cursor = cursor
        self.previewEditable = previewEditable
        self.close = close
        self.sharedViewport = viewport
        self.detached = detached
        self.toggleDock = toggleDock
        self.preview = preview
    }
    private var followsGrid: Bool { preview != nil }
    private static let emptyPreview = AudioClip(id: UUID(), name: "", startTime: 0, duration: 0, midi: MIDIItem())
    private var editable: Bool {
        guard let clip, clip.frozenMIDI != true, show.canControl(), !TrackRecording.shared.recording else { return false }
        guard followsGrid else { return true }
        guard previewEditable else { return false }
        let t = show.timelinePlaybackTransport, pos = show.timelinePlaybackTransport.editPosition ?? show.timelinePlaybackTransport.position
        return !t.playing && t.paused != true && !t.subPlay.playing && row?.id == show.selectedTrackForActions && clip.startTime <= pos && pos < clip.startTime + clip.duration
    }
    @State private var selected = Set<UUID>()
    private func transposeNotes(_ semitones: Int) {
        guard editable, let clip, var midi = clip.midi, midi.transposeNotes(by: semitones, selection: selected) else { return }
        show.setMIDIItem(clip.id, midi: midi)
    }
    private func pitchControl(_ title: LocalizedStringKey, amount: Int) -> some View {
        HStack(spacing: Self.touchLayout ? 6 : 3) {
            Text(title)
            Button { transposeNotes(-amount) } label: { pitchButtonLabel(amount == 1 ? "−" : "−12") }
            Button { transposeNotes(amount) } label: { pitchButtonLabel(amount == 1 ? "+" : "+12") }
        }
        #if os(iOS)
        .buttonStyle(.plain)
        #endif
        .fixedSize().accessibilityElement(children: .contain).accessibilityLabel(Text(title))
    }
    /// Touch screens space the bottom controls apart and give each one a
    /// finger-sized target; the Mac keeps its compact toolbar.
    #if os(iOS)
    static let touchLayout = true
    #else
    static let touchLayout = false
    #endif
    @ViewBuilder private func pitchButtonLabel(_ title: String) -> some View {
        if Self.touchLayout {
            Text(verbatim: title).font(.jarasSystem(size: 13, weight: .semibold))
                .frame(minWidth: 36, minHeight: 28)
                .foregroundStyle(.white)
                .background(Color(hex: 0x454545), in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
        } else {
            Text(verbatim: title)
        }
    }
    private var viewport: Binding<MIDIPianoViewport> { sharedViewport ?? $localViewport }
    private var scale: Double {
        get { viewport.wrappedValue.scale }
        nonmutating set { viewport.wrappedValue.scale = newValue }
    }
    private var keyHeight: Double {
        get { viewport.wrappedValue.keyHeight }
        nonmutating set { viewport.wrappedValue.keyHeight = newValue }
    }
    private var zoomMemory: Double? {
        get { viewport.wrappedValue.zoomMemory }
        nonmutating set { viewport.wrappedValue.zoomMemory = newValue }
    }
    private var heightMemory: Double? {
        get { viewport.wrappedValue.heightMemory }
        nonmutating set { viewport.wrappedValue.heightMemory = newValue }
    }
    @State private var creationVelocity = 100
    @State private var strength = 1.0
    @State private var quantizeLengths = false
    @State private var quantizeOpen = false
    @State private var channel = 0
    private var row: Track? {
        guard let item, let song = show.current else { return nil }
        if followsGrid { return song.tracks.first { $0.id == show.selectedTrackForActions } }
        return song.tracks.first { $0.clips.contains { $0.id == item } }
    }
    private var clip: AudioClip? { row?.clips.first { $0.id == item } }
    private func insertChord(_ chord: LibraryMIDIChord) -> Bool {
        guard editable, let clip, var midi = clip.midi, let song = show.current else { return false }
        let transport = show.timelinePlaybackTransport
        let cursor = transport.editPosition ?? transport.position
        guard cursor >= clip.startTime, cursor < clip.startTime + clip.duration else { return false }
        let section = song.tempoSection(at: cursor)
        let segments = song.tempoAudioSegments(clip)
        func sourceBeat(_ position: Double) -> Double {
            let part = segments.last { $0.startTime <= position } ?? clip
            return (part.sourceOffset + (position - part.startTime) * part.audioRate) * midi.sourceBPM / 60
        }
        let start = sourceBeat(cursor)
        let notes = chord.notes(start: start, length: sourceBeat(cursor + section.barSeconds) - start,
                                velocity: creationVelocity, channel: max(1, channel))
        midi.notes += notes
        show.setMIDIItem(clip.id, midi: midi)
        selected = Set(notes.map(\.id))
        return true
    }

    private func gridBinding<T>(_ key: WritableKeyPath<MIDIGrid,T>, _ fallback: T) -> Binding<T> {
        Binding(get: { clip?.midi?.grid[keyPath: key] ?? fallback }, set: { value in
            guard editable, let item, var midi = clip?.midi else { return }; midi.grid[keyPath:key] = value; show.setMIDIItem(item,midi:midi)
        })
    }
    private func changeScale(_ value: Double) {
        scale = min(MIDIPianoLimits.zoom.upperBound, max(MIDIPianoLimits.zoom.lowerBound, value))
        if scale > MIDIPianoLimits.zoom.lowerBound + 0.000001 { zoomMemory = nil }
    }
    private func changeHeight(_ value: Double) {
        // Wheel input already stops at its own viewport's fit; the published
        // viewport can still be one update behind it.
        let range = MIDIPianoLimits.height
        keyHeight = min(range.upperBound, max(range.lowerBound, value))
        if keyHeight > MIDIPianoLimits.height(fitting: keyFit.viewport).lowerBound + 0.01 { heightMemory = nil }
    }
    private var zoomControls: some View {
        let zoom = MIDIPianoLimits.zoom, height = MIDIPianoLimits.height(fitting: keyFit.viewport)
        return DesktopZoomControls(
            height: .init(label: "Note height", toggleLabel: "Toggle note height", id: "piano-note-height",
                          value: Binding(get: { keyHeight }, set: changeHeight), range: height, active: heightMemory != nil, toggle: {
                              if let saved = heightMemory { keyHeight = saved; heightMemory = nil }
                              else if keyHeight > height.lowerBound { heightMemory = keyHeight; keyHeight = height.lowerBound }
                          }),
            time: .init(label: "Piano Roll zoom", toggleLabel: "Toggle Piano Roll zoom", id: "piano-time-zoom",
                        value: Binding(get: { log(scale) }, set: { changeScale(exp($0)) }),
                        range: log(zoom.lowerBound)...log(zoom.upperBound), active: zoomMemory != nil, toggle: {
                            if let saved = zoomMemory { changeScale(saved) }
                            else if scale > zoom.lowerBound { zoomMemory = scale; scale = zoom.lowerBound }
                        }))
    }
    private var creationVelocityControl: some View {
        HStack(spacing: 10) {
            #if os(iOS)
            HStack(spacing: 7) {
                Text(verbatim: "Create Velocity").fixedSize()
                Button { creationVelocity -= 1 } label: {
                    Image(systemName: "minus").frame(width: 29, height: 28).contentShape(Rectangle())
                }.disabled(creationVelocity == 1).accessibilityLabel("Decrease Create Velocity")
                Text("\(creationVelocity)").monospacedDigit().frame(width: 28)
                    .accessibilityLabel(Text(verbatim: "Create Velocity"))
                Button { creationVelocity += 1 } label: {
                    Image(systemName: "plus").frame(width: 29, height: 28).contentShape(Rectangle())
                }.disabled(creationVelocity == 127).accessibilityLabel("Increase Create Velocity")
            }.disabled(!editable)
            #else
            Text(verbatim: "Create Velocity")
            Stepper(value: $creationVelocity, in: 1...127) {
                Text("\(creationVelocity)").monospacedDigit().frame(width: 30)
            }.frame(width: 75).accessibilityLabel(Text(verbatim: "Create Velocity")).disabled(!editable)
            #endif
        }.fixedSize(horizontal: true, vertical: false)
    }

    /// Changes the project's selected track; the preview follows it.
    private var trackPicker: some View {
        let tracks = show.current?.tracks ?? []
        return Picker("Pista", selection: Binding<UUID?>(
            get: { show.selectedTrackForActions },
            set: { id in
                guard let id else { return }
                show.setMixerTrackSelection([id], anchor: id)
                show.revealSelectedMixerTrack(id)
            })) {
            if show.selectedTrackForActions == nil { Text(verbatim: "—").tag(UUID?.none) }
            ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                Text(verbatim: "\(index + 1)  \(track.name)").tag(Optional(track.id))
            }
        }
        .labelsHidden().frame(width: 170)
        .accessibilityLabel("Pista do MIDI Preview")
        .accessibilityIdentifier("midi-preview-track")
    }

    var body: some View {
        VStack(spacing: 0) {
            if let clip = self.clip ?? (followsGrid ? Self.emptyPreview : nil), let midi = clip.midi {
                let visibleNotes = midi.notes.filter { channel == 0 || $0.channel == channel }
                let visibleSelection = selected.intersection(visibleNotes.map(\.id))
                let quantizeTargets = visibleSelection.isEmpty ? Set(visibleNotes.map(\.id)) : visibleSelection
                let gridControls = HStack(spacing: 12) {
                    Picker("Grade",selection:gridBinding(\.division,16)) { ForEach(MIDIGrid.divisions,id:\.self) { Text($0 == 1 ? "1" : "1/\($0)").tag($0) } }.frame(width:120)
                    Picker("",selection:gridBinding(\.mode,.straight)) { ForEach(MIDIGridMode.allCases,id:\.self) { Text($0.title).tag($0) } }.labelsHidden().frame(width:108)
                    if midi.grid.mode == .swing {
                        Slider(value:gridBinding(\.swing,0.5),in:0...0.95).frame(width:85)
                        Text("\(Int(midi.grid.swing*100))%").monospacedDigit().frame(width:36)
                    }
                    Button("Quantizar…") { quantizeOpen = true }.disabled(visibleNotes.isEmpty).popover(isPresented:$quantizeOpen) {
                        VStack(alignment:.leading,spacing:12) {
                            Text(channel == 0 && visibleSelection.isEmpty ? "Quantizar todas as notas" : "Quantizar \(quantizeTargets.count) notas").font(.jarasHeadline)
                            HStack { Text("Força"); Slider(value:$strength,in:0...1); Text("\(Int(strength*100))%").monospacedDigit().frame(width:38) }
                            Toggle("Quantizar também o final das notas",isOn:$quantizeLengths)
                            HStack { Button("Cancelar") { quantizeOpen = false }; Spacer(); Button("Quantizar") {
                                var next=midi; next.notes=midi.grid.quantize(midi.notes,selected:quantizeTargets,strength:strength,lengths:quantizeLengths)
                                show.setMIDIItem(clip.id,midi:next); quantizeOpen=false
                            }.keyboardShortcut(.defaultAction) }
                        }.padding(16).frame(width:320)
                    }
                }.fixedSize(horizontal: true, vertical: false).disabled(!editable)
                HStack(spacing: 10) {
                    ScrollView(.horizontal, showsIndicators: true) {
                        HStack(spacing: 12) {
                            HStack(spacing: 12) {
                                if followsGrid { trackPicker }
                                gridControls
                                creationVelocityControl
                            }.background(GeometryReader { geometry in
                                Color.clear.preference(key: MIDIToolbarControlsWidth.self, value: geometry.size.width)
                            })
                            // Centered in the free space before the zoom controls.
                            MIDIHoverNoteDisplay(hover: hoverNote)
                                .padding(.leading, max(0, (toolbarWidths.width - toolbarWidths.height - MIDIHoverNoteDisplay.width) / 2 - 12))
                        }.fixedSize(horizontal: true, vertical: false)
                    }.fixedSize(horizontal: false, vertical: true)
                        .background(GeometryReader { geometry in
                            Color.clear.preference(key: MIDIToolbarScrollWidth.self, value: geometry.size.width)
                        })
                        .onPreferenceChange(MIDIToolbarScrollWidth.self) { width in
                            if abs(toolbarWidths.width - width) >= 0.5 { toolbarWidths.width = width }
                        }
                        .onPreferenceChange(MIDIToolbarControlsWidth.self) { width in
                            if abs(toolbarWidths.height - width) >= 0.5 { toolbarWidths.height = width }
                        }
                    HStack(spacing: 5) {
                        if let toggleDock {
                            Button(action: toggleDock) {
                                Image(systemName: detached ? "arrow.down.to.line" : "arrow.up.right.square")
                                    .font(.jarasSystem(size: 14, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 32, height: 24)
                                    .background(Color(hex: 0x454545), in: RoundedRectangle(cornerRadius: 4))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .accessibilityLabel(detached ? "Indexar MIDI Preview" : "Desindexar MIDI Preview")
                                .accessibilityIdentifier("native-midi-preview-dock")
                        }
                        zoomControls
                    }.fixedSize(horizontal: true, vertical: false)
                }.padding(.horizontal, 10).padding(.vertical, 6)
                Divider()
                if let preview {
                    preview(.init(zoom: scale, height: keyHeight, keyFit: keyFit, hoverNote: hoverNote,
                                  auditionTrack: show.selectedTrackForActions, changeZoom: changeScale, changeHeight: changeHeight, velocity: creationVelocity, filter: channel,
                                  snapEnabled: snapEnabled, selected: selected, select: { selected = $0 }, commit: { notes in
                        guard editable, let current = self.clip, current.id == clip.id, var value = current.midi else { return }
                        value.notes = notes; show.setMIDIItem(current.id, midi: value)
                    }, insertChord: insertChord, undo: { show.undo() }, redo: { show.redo() }))
                } else {
                #if os(macOS)
                MIDIPianoRoll(clip: clip, selected: $selected, scale: scale, keyHeight: keyHeight, creationVelocity: creationVelocity,
                    channel: max(1, channel), channelFilter: channel, zoomChanged: changeScale, heightChanged: changeHeight,
                    keyFit: keyFit, hoverNote: hoverNote, auditionTrack: row?.id,
                    playing: show.timelinePlaybackTransport.playing, cursor: cursor, snapEnabled: snapEnabled,
                    followsGrid: followsGrid, enabled: show.canControl() && !TrackRecording.shared.recording,
                    segments:show.current?.tempoAudioSegments(clip) ?? [clip],
                    song: show.current, revision: show.projectRevision,
                    commit:{ notes in var next=midi; next.notes=notes; show.setMIDIItem(clip.id,midi:next) },
                    insertChord: insertChord, seek:{ show.send(show.snapshot.transport.playing ? .seek : .editSeek,value:$0) },
                    undo:{ show.undo() },redo:{ show.redo() })
                    .jarasHelp("Click the ruler to set the playback position")
                #endif
                }
                HStack(spacing: Self.touchLayout ? 22 : 10) {
                    #if os(macOS)
                    Text("Shift: mover e redimensionar sem encaixe").foregroundStyle(JarasTheme.secondary).lineLimit(1).layoutPriority(-1)
                    #endif
                    Spacer()
                    Picker(selection: $channel) {
                        Text(verbatim: "Omni").tag(0)
                        ForEach(1...16, id: \.self) { Text("\($0)").tag($0) }
                    } label: { Text(verbatim: "Filter") }
                        .frame(width: 104)
                        .accessibilityIdentifier("midi-channel-filter")
                        .jarasHelp("Show notes from all channels or only the selected channel")
                    Button { snapEnabled.toggle() } label: {
                        TransportControlIcon(name: "magnet")
                            .foregroundStyle(snapEnabled ? JarasTheme.green : JarasTheme.yellow)
                            .frame(width: Self.touchLayout ? 36 : 24, height: Self.touchLayout ? 28 : 24)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel("MIDI snapping")
                        .accessibilityIdentifier(followsGrid ? "midi-preview-snap" : "piano-roll-snap")
                        .accessibilityValue(snapEnabled ? "On" : "Off")
                        .jarasHelp(snapEnabled ? "Snap on — Shift temporarily disables snapping" : "Snap off — free positioning")
                    HStack(spacing: Self.touchLayout ? 22 : 8) {
                        pitchControl("Transpose", amount: 1)
                        pitchControl("Octave", amount: 12)
                        Text("Velocity")
                        SelectedVelocityControl(notes: visibleNotes, selection: visibleSelection) { value in
                            guard editable, var next = self.clip?.midi, !visibleSelection.isEmpty else { return }
                            for i in next.notes.indices where visibleSelection.contains(next.notes[i].id) {
                                next.notes[i].velocity = value
                            }
                            show.setMIDIItem(clip.id, midi: next)
                        }.disabled(visibleSelection.isEmpty)
                        Text(channel == 0 ? "\(midi.notes.count) notas" : "\(visibleNotes.count)/\(midi.notes.count) notas").foregroundStyle(JarasTheme.secondary)
                    }.disabled(!editable)
                }.font(.jarasCaption)
                    .controlSize(followsGrid ? .small : .regular)
                    .padding(.horizontal, 10)
                    .padding(.vertical, Self.touchLayout ? 6 : followsGrid ? 2 : 10)
            } else { Text("O item MIDI foi removido.").padding(); Button("Fechar",action:close) }
        }.background(JarasTheme.background).foregroundStyle(JarasTheme.text)
            .onChange(of: updateTitle == nil ? nil : row?.name) { name in
                if let name { updateTitle?(name) }
            }
            .onChange(of:item) { _ in selected.removeAll(); quantizeOpen = false }
            .onChange(of:channel) { value in
                selected.formIntersection((clip?.midi?.notes ?? []).filter { value == 0 || $0.channel == value }.map(\.id))
            }
            .onChange(of:show.snapshot.project.id) { if $0 != project { close() } }
    }
}

private struct SelectedVelocityControl: View {
    let notes: [MIDINote]
    let selection: Set<UUID>
    let set: (Int) -> Void
    @FocusState private var typing: Bool
    @State private var draft = ""
    @State private var editingSelection = Set<UUID>()

    var body: some View {
        let selected = notes.lazy.filter { selection.contains($0.id) }
        let first = selected.first?.velocity ?? 100
        let mixed = selected.contains { $0.velocity != first }
        let reference = mixed ? min(126, max(2, first)) : first
        let display = selection.isEmpty || mixed ? "-" : String(reference)
        HStack(spacing: 3) {
            TextField("", text: Binding(get: { typing ? draft : display }, set: { draft = $0 }))
                .accessibilityLabel(Text(verbatim: "Velocity"))
                .focused($typing).monospacedDigit().multilineTextAlignment(.center).frame(width: 38)
                .onChange(of: typing) { focused in
                    if focused { draft = display; editingSelection = selection }
                    else if editingSelection == selection, let value = Int(draft), (1...127).contains(value), mixed || value != reference { set(value) }
                }
                .onSubmit { typing = false }
            Stepper("", value: Binding(get: { reference }, set: { value in
                draft = String(value)
                set(value)
            }), in: 1...127).labelsHidden().accessibilityLabel(Text(verbatim: "Velocity"))
        }
        .onChange(of: selection) { _ in draft = display; typing = false }
    }
}

#if os(macOS)
private struct MIDIPianoRoll: NSViewRepresentable {
    let clip: AudioClip
    @Binding var selected: Set<UUID>
    let scale: Double
    let keyHeight: Double
    let creationVelocity: Int
    let channel: Int
    let channelFilter: Int
    let zoomChanged, heightChanged: (Double) -> Void
    let keyFit: MIDIPianoKeyFit
    let hoverNote: MIDIHoverNote
    let auditionTrack: UUID?
    let playing: Bool
    let cursor: Double
    let snapEnabled: Bool
    let followsGrid: Bool
    let enabled: Bool
    let segments: [AudioClip]
    let song: Song?
    let revision: UInt64
    let commit: ([MIDINote]) -> Void
    let insertChord: (LibraryMIDIChord) -> Bool
    let seek: (Double) -> Void
    let undo: () -> Void
    let redo: () -> Void
    func makeNSView(context:Context) -> NSScrollView {
        let scroll=MIDIPianoScrollView(); scroll.hasHorizontalScroller=true; scroll.hasVerticalScroller=true; scroll.autohidesScrollers=true
        scroll.backgroundColor=NSColor(JarasTheme.background); scroll.horizontalScrollElasticity = .none; scroll.verticalScrollElasticity = .none
        let canvas=MIDIPianoCanvas(); scroll.documentView=canvas
        return scroll
    }
    func updateNSView(_ scroll:NSScrollView,context:Context) {
        guard let canvas=scroll.documentView as? MIDIPianoCanvas else{return}
        (scroll as? MIDIPianoScrollView)?.zoomChanged = zoomChanged
        (scroll as? MIDIPianoScrollView)?.heightChanged = heightChanged
        (scroll as? MIDIPianoScrollView)?.keyFit = keyFit
        if scroll.contentSize.height > 0 { keyFit.report(scroll.contentSize.height - canvas.rulerHeight) }
        let previousScale = canvas.scale, previousHeight = canvas.keyHeight, previousCursor = canvas.cursorBeat
        let origin = scroll.contentView.bounds.origin
        canvas.followsGrid = followsGrid
        canvas.snapEnabled = snapEnabled
        canvas.insertChord = insertChord
        canvas.commit=commit; canvas.selectionChanged={ selected=$0 };canvas.undoEdit=undo;canvas.redoEdit=redo;canvas.seek=seek
        canvas.creationVelocity = creationVelocity
        canvas.hoverNote = hoverNote
        canvas.auditionTrack = auditionTrack
        if canvas.playbackActive != playing { canvas.playbackActive = playing; canvas.needsDisplay = true }
        canvas.channel=channel;canvas.channelFilter=channelFilter;canvas.isEditable=enabled
        canvas.update(clip:clip,selected:selected,scale:scale,keyHeight:keyHeight,cursor:cursor,width:scroll.contentSize.width,segments:segments,
                      song: song, revision: revision)
        if canvas.initialScroll, (previousScale != canvas.scale || previousHeight != canvas.keyHeight) {
            let target = canvas.pianoFitted(canvas.rescaledOrigin(origin, viewportHeight: scroll.contentSize.height,
                                               previousScale: previousScale, previousHeight: previousHeight),
                                            viewportHeight: scroll.contentSize.height)
            scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(
                CGRect(origin: target, size: scroll.contentView.bounds.size)).origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        if followsGrid && (previousCursor != canvas.cursorBeat || !canvas.initialScroll) {
            (scroll as? MIDIPianoScrollView)?.centerGridCursor()
        }
        if !canvas.initialScroll, let scroll=scroll as? MIDIPianoScrollView {
            let pitches=canvas.visibleNotes.map(\.pitch)
            scroll.initialPitch=CGFloat((pitches.min() ?? 60)+(pitches.max() ?? 60))/2
            scroll.needsLayout=true
        }
    }
}

/// Wait for the actual viewport before centering; SwiftUI's first update can be zero-sized.
private final class MIDIPianoScrollView: NSScrollView {
    var initialPitch: CGFloat?
    var zoomChanged, heightChanged: ((Double) -> Void)?
    var keyFit: MIDIPianoKeyFit?
    private var keyArea: CGFloat { contentSize.height - ((documentView as? MIDIPianoCanvas)?.rulerHeight ?? 24) }
    private var wheelGesture = MIDIPianoWheelGesture()
    override func scrollWheel(with event: NSEvent) {
        guard let canvas = documentView as? MIDIPianoCanvas, let motion = wheelGesture.motion(for: event) else { return }
        var origin = contentView.bounds.origin
        switch motion {
        case .height(let factor):
            keyFit?.report(keyArea)
            let old = canvas.keyHeight, range = MIDIPianoLimits.height(fitting: keyArea)
            let next = min(range.upperBound,max(range.lowerBound,old * factor))
            guard next != old else { return }
            canvas.keyHeight = next
            origin = canvas.rescaledOrigin(origin, viewportHeight: contentSize.height, previousScale: canvas.scale, previousHeight: old)
            canvas.setZoom(canvas.scale, viewportWidth: contentSize.width)
            heightChanged?(next)
        case .vertical(let delta): origin.y -= delta
        case .horizontal(let delta): origin.x -= delta
        case .zoom(let factor):
            let point = canvas.convert(event.locationInWindow, from: nil)
            let anchor = max(point.x, origin.x + canvas.keyboardWidth) - canvas.keyboardWidth - canvas.horizontalPadding
            let old = canvas.scale
            let next = min(MIDIPianoLimits.zoom.upperBound, max(MIDIPianoLimits.zoom.lowerBound, old * factor))
            guard next != old else { return }
            origin.x += anchor * (next / old - 1)
            canvas.setZoom(next, viewportWidth: contentSize.width)
            zoomChanged?(next)
        }
        origin = canvas.pianoFitted(origin, viewportHeight: contentSize.height)
        contentView.scroll(to: contentView.constrainBoundsRect(CGRect(origin: origin, size: contentView.bounds.size)).origin)
        reflectScrolledClipView(contentView)
    }
    private var followsGridCursor: Bool { (documentView as? MIDIPianoCanvas)?.followsGrid == true }
    func centerGridCursor() {
        guard let canvas = documentView as? MIDIPianoCanvas, contentSize.width > canvas.keyboardWidth else { return }
        let target = CGPoint(x: canvas.cursorBeat * canvas.scale, y: contentView.bounds.minY)
        contentView.scroll(to: contentView.constrainBoundsRect(CGRect(origin: target, size: contentView.bounds.size)).origin)
        reflectScrolledClipView(contentView)
    }
    private var drawnBounds=CGRect.null
    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        if drawnBounds != clipView.bounds {
            drawnBounds=clipView.bounds
            documentView?.needsDisplay=true // Keyboard/ruler stay pinned while content scrolls.
        }
    }
    override func layout() {
        super.layout()
        keyFit?.report(keyArea)
        guard let pitch=initialPitch, contentSize.height>40,
              let canvas=documentView as? MIDIPianoCanvas, !canvas.initialScroll else { return }
        initialPitch=nil; canvas.initialScroll=true
        let center=canvas.rulerHeight+(127-pitch)*canvas.keyHeight+canvas.keyHeight/2
        contentView.scroll(to: canvas.pianoFitted(CGPoint(x: followsGridCursor ? contentView.bounds.origin.x : 0, y: max(0,center-contentSize.height/2)),
                                                  viewportHeight: contentSize.height))
        if followsGridCursor { centerGridCursor() }
        reflectScrolledClipView(contentView)
        canvas.needsDisplay=true
    }
}

private struct MIDIPianoWheelGesture {
    enum Motion { case vertical(CGFloat), horizontal(CGFloat), zoom(Double), height(Double) }
    private enum Axis { case horizontal, vertical, zoom, height }
    private var axis: Axis?

    mutating func motion(for event: NSEvent) -> Motion? {
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        let gesture = !event.phase.isEmpty || !event.momentumPhase.isEmpty
        if event.phase.contains(.began) || !gesture { axis = nil }
        guard dx != 0 || dy != 0 else { return nil }
        let horizontal = abs(dx) > abs(dy)
        let direction = axis ?? (event.modifierFlags.contains(.option) ? .vertical :
            event.modifierFlags.contains(.command) ? .height :
            event.modifierFlags.contains(.shift) || NSEvent.pressedMouseButtons & 1 != 0 || horizontal ? .horizontal : .zoom)
        if gesture { axis = direction }
        let step: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 18
        switch direction {
        case .vertical: return .vertical(dy * step)
        case .horizontal: return .horizontal((horizontal ? dx : dy) * step)
        case .height, .zoom:
            guard event.momentumPhase.isEmpty else { return nil }
            let sensitivity = event.hasPreciseScrollingDeltas ? TimelineZoomLimits.preciseSensitivity : TimelineZoomLimits.wheelSensitivity
            let factor = exp(dy * sensitivity)
            return direction == .height ? .height(factor) : .zoom(factor)
        }
    }
}

/// A single native canvas: dragging notes never rebuilds a SwiftUI view tree.
class MIDIPianoCanvas: NSView {
    override var isFlipped:Bool { true }
    override var acceptsFirstResponder:Bool { true }
    override func acceptsFirstMouse(for event:NSEvent?)->Bool{true}
    static let zoomRange = MIDIPianoLimits.zoom
    static let heightRange = MIDIPianoLimits.height
    let keyboardWidth: CGFloat = 64, rulerHeight: CGFloat = 24
    fileprivate(set) var keyHeight: CGFloat = 18
    var initialScroll=false
    var isEditable=true
    var creationVelocity = 100, channel=1
    var channelFilter=0 {
        didSet {
            guard channelFilter != oldValue else { return }
            if edit != nil { notes=originals;edit=nil;box=nil }
            selected.formIntersection(visibleNotes.map(\.id));needsDisplay=true
        }
    }
    var insertChord: (LibraryMIDIChord) -> Bool = { _ in false }
    private static let chordType = NSPasteboard.PasteboardType(LibraryMIDIChord.transferType)
    private var hoverCursor: NSCursor?
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        }
        releaseHoverCursor()
        if newWindow == nil { pressKey(nil) }
        super.viewWillMove(toWindow: newWindow)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registerForDraggedTypes([Self.chordType])
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(releaseHoverCursor),
                                                   name: NSWindow.didResignKeyNotification, object: window)
        }
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard isEditable, sender.draggingPasteboard.availableType(from: [Self.chordType]) != nil else { return [] }
        return .copy
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard isEditable, let data = sender.draggingPasteboard.data(forType: Self.chordType),
              let name = String(data: data, encoding: .utf8),
              let chord = LibraryMIDIChord.catalog.first(where: { $0.name == name }) else { return false }
        return insertChord(chord)
    }
    var commit:([MIDINote])->Void={_ in}
    var seek:(Double)->Void={_ in}
    var selectionChanged:(Set<UUID>)->Void={_ in}
    var undoEdit:()->Void={}, redoEdit:()->Void={}
    private(set) var notes:[MIDINote]=[]
    var visibleNotes:[MIDINote] { channelFilter == 0 ? notes : notes.filter { $0.channel == channelFilter } }
    private(set) var scale: CGFloat = 100
    private var endBeat = 0.0
    private var selected=Set<UUID>(), grid=MIDIGrid(), sourceStart=0.0, sourceEnd=16.0
    private(set) var cursorBeat = 0.0
    var followsGrid = false
    var snapEnabled = true
    private(set) var horizontalPadding: CGFloat = 0
    private var beatOrigin: CGFloat { keyboardWidth + horizontalPadding }
    private var dragOrigin=CGPoint.zero, originals:[MIDINote]=[], edit:Edit?, box:CGRect?
    private var sourceBPM=120.0, playbackSegments:[AudioClip]=[]
    private var rulerPress:CGPoint?, rulerDragged=false
    private var contextPress: CGPoint?
    private var menuActions: [() -> Void] = []
    private var song: Song?
    private var gridRevision: UInt64?
    private var rulerSections: [TimelineTempoSection] = []
    private var musicalLabels = TimelineTimeRuler.MusicalLabels(sections: [])
    private enum Edit { case create(UUID),move(UUID),left(UUID),right(UUID),select }
    /// Keeps A0–C8 in view once the visible key area holds 88 rows.
    func pianoFitted(_ origin: CGPoint, viewportHeight: CGFloat) -> CGPoint {
        guard keyHeight > 0 else { return origin }
        let rows = Double(max(0, viewportHeight - rulerHeight) / keyHeight)
        return CGPoint(x: origin.x, y: MIDIPianoLimits.topRow(Double(origin.y / keyHeight), visibleRows: rows) * keyHeight)
    }
    func update(clip:AudioClip,selected:Set<UUID>,scale:Double,keyHeight:Double = 18,cursor:Double,width:CGFloat,segments:[AudioClip] = [],
                song: Song? = nil, revision: UInt64 = 0) {
        guard let midi=clip.midi else{return}
        if edit == nil { notes=midi.notes; self.selected=selected.intersection(visibleNotes.map(\.id)) }
        self.keyHeight = keyHeight
        grid=midi.grid
        if self.song?.id != song?.id || gridRevision != revision {
            self.song = song
            gridRevision = revision
            rulerSections = song.map { $0.tempoSections(until: $0.timelineScrollEnd) } ?? []
            musicalLabels = TimelineTimeRuler.MusicalLabels(sections: rulerSections)
        }
        sourceBPM=midi.sourceBPM;playbackSegments=segments.isEmpty ? [clip] : segments
        sourceStart=clip.sourceOffset*midi.sourceBPM/60
        sourceEnd=sourceStart+clip.duration*clip.audioRate*midi.sourceBPM/60
        cursorBeat=sourceStart+(cursor-clip.startTime)*clip.audioRate*midi.sourceBPM/60
        if let last=segments.last { sourceEnd=(last.sourceOffset+last.duration*last.audioRate)*midi.sourceBPM/60 }
        if let active=segments.last(where:{$0.startTime<=cursor}) ?? segments.first {
            cursorBeat=(active.sourceOffset+(cursor-active.startTime)*active.audioRate)*midi.sourceBPM/60
        }
        endBeat=max(sourceEnd,midi.notes.map(\.end).max() ?? 0)
        if previewLayout != nil { self.scale = scale; needsDisplay = true }
        else { setZoom(scale, viewportWidth: width) }
    }
    func setZoom(_ value: CGFloat, viewportWidth: CGFloat) {
        scale = value
        horizontalPadding = followsGrid ? max(0, viewportWidth - keyboardWidth) / 2 : 0
        setFrameSize(CGSize(width: max(viewportWidth, beatOrigin + CGFloat(endBeat + 4) * scale + horizontalPadding),
                            height: 128 * keyHeight + rulerHeight))
        needsDisplay=true
    }
    func rescaledOrigin(_ origin: CGPoint, viewportHeight: CGFloat, previousScale: CGFloat, previousHeight: CGFloat) -> CGPoint {
        let center = max(0, viewportHeight - rulerHeight) / 2
        return CGPoint(x: origin.x * scale / previousScale, y: (origin.y + center) * keyHeight / previousHeight - center)
    }
    private func point(_ event:NSEvent)->CGPoint { convert(event.locationInWindow,from:nil) }
    struct PreviewLayout {
        let left, pixelsPerSecond, topPitch, keys, ruler: CGFloat
    }
    var previewLayout: PreviewLayout?
    func cancelPreviewGesture() { edit = nil; box = nil; selected.removeAll(); originals = []; notes = [] }
    private func beat(_ p:CGPoint)->Double {
        guard let v = previewLayout else { return max(0,Double((p.x-beatOrigin)/scale)) }
        let time = v.left + (p.x-v.keys)/v.pixelsPerSecond
        guard let segment = playbackSegments.last(where: { $0.startTime <= time }) ?? playbackSegments.first else { return 0 }
        return max(0,(segment.sourceOffset + (time-segment.startTime)*segment.audioRate)*sourceBPM/60)
    }
    private func pitch(_ p:CGPoint)->Int {
        let row = (p.y - (previewLayout?.ruler ?? rulerHeight))/keyHeight + (previewLayout?.topPitch ?? 0)
        return min(127,max(0,127-Int(floor(row))))
    }
    func hasNote(at point: CGPoint) -> Bool { visibleNotes.contains { rect($0).contains(point) } }
    private func rect(_ n:MIDINote)->CGRect {
        guard let v = previewLayout else { return CGRect(x:beatOrigin+CGFloat(n.start)*scale,y:rulerHeight+CGFloat(127-n.pitch)*keyHeight+MIDIPianoLimits.noteInset(keyHeight),width:max(2,CGFloat(n.length)*scale),height:max(1,keyHeight-2*MIDIPianoLimits.noteInset(keyHeight))) }
        func x(_ beat: Double) -> Double {
            let source = beat*60/sourceBPM
            guard let seg = playbackSegments.last(where: { $0.sourceOffset <= source }) ?? playbackSegments.first else { return v.keys }
            return v.keys + (seg.startTime+(source-seg.sourceOffset)/seg.audioRate-v.left)*v.pixelsPerSecond
        }
        let start = x(n.start)
        let inset = MIDIPianoLimits.noteInset(keyHeight)
        return CGRect(x: start, y: v.ruler+(Double(127-n.pitch)-v.topPitch)*keyHeight+inset,
                      width: max(2,x(n.end)-start), height: max(1,keyHeight-2*inset))
    }
    private var rulerRect:CGRect { CGRect(x:visibleRect.minX+keyboardWidth,y:visibleRect.minY,width:max(0,visibleRect.width-keyboardWidth),height:rulerHeight) }
    private func timelineTime(for sourceBeat: Double) -> Double {
        let source = sourceBeat * 60 / sourceBPM
        guard let segment = playbackSegments.last(where: { $0.sourceOffset <= source }) ?? playbackSegments.first else { return 0 }
        return segment.startTime + (source - segment.sourceOffset) / segment.audioRate
    }
    private func sourceBeat(at time: Double) -> Double {
        guard let segment = playbackSegments.last(where: { $0.startTime <= time }) ?? playbackSegments.first else { return 0 }
        return (segment.sourceOffset + (time - segment.startTime) * segment.audioRate) * sourceBPM / 60
    }
    private func rulerExtent(in visible: CGRect) -> (start: Double, end: Double, pixelsPerSecond: Double) {
        let start = timelineTime(for: beat(CGPoint(x: visible.minX + keyboardWidth, y: 0)))
        let end = timelineTime(for: beat(CGPoint(x: visible.maxX, y: 0)))
        let scale = Double(max(1, visible.width - keyboardWidth)) / max(1e-9, end - start)
        return (max(0, start), end, scale)
    }
    func projectRulerMarks(in visible: CGRect) -> [TimelineTimeRuler.Tick] {
        guard let song else { return [] }
        let extent = rulerExtent(in: visible)
        return TimelineTimeRuler.ticks(in: rulerSections, from: extent.start, to: extent.end,
            pixelsPerSecond: extent.pixelsPerSecond, divisions: song.projectTime.divisions, musical: musicalLabels)
    }
    private func seekFromRuler(_ point: CGPoint, free: Bool) {
        guard let first = playbackSegments.first, let last = playbackSegments.last else { return }
        let source = beat(point)
        let time: Double
        if let song {
            time = TimelineTempo.snap(timelineTime(for: source), song: song,
                pixelsPerSecond: rulerExtent(in: visibleRect).pixelsPerSecond, enabled: !free && snapEnabled,
                includeItemEdges: true, rulerSections: rulerSections)
        } else {
            time = timelineTime(for: grid.snap(source, bypass: free || !snapEnabled))
        }
        let position = min(last.startTime + last.duration, max(first.startTime, time))
        guard position.isFinite else { return }
        cursorBeat = sourceBeat(at: position)
        seek(position)
        needsDisplay = true
    }
    private static var noteLabels = [Int: (NSAttributedString, CGFloat)]()
    private static func label(for note: MIDINote) -> (NSAttributedString, CGFloat) {
        let key = note.pitch * 128 + note.velocity
        if let cached = noteLabels[key] { return cached }
        let text = NSAttributedString(string: MIDINote.label(pitch: note.pitch, velocity: note.velocity),
            attributes: [.font: NSFont.jarasSystemFont(ofSize: 10), .foregroundColor: NSColor.black])
        let result = (text, ceil(text.size().width))
        noteLabels[key] = result
        return result
    }
    func drawNotes(in visible: CGRect) {
        for note in visibleNotes {let r=rect(note);guard r.intersects(visible) else{continue}
            MIDINoteColor.nsColor(pitch: note.pitch).withAlphaComponent(selected.contains(note.id) ? 1:0.55+Double(note.velocity)/127*0.25).setFill()
            NSBezierPath(roundedRect:r,xRadius:2,yRadius:2).fill()
            if selected.contains(note.id) {NSColor.white.setStroke();let border=NSBezierPath(rect:r.insetBy(dx:0.5,dy:0.5));border.lineWidth=1;border.stroke()}
            let (label, width) = Self.label(for: note)
            if r.width >= width + 6, r.height >= 11 { label.draw(at: CGPoint(x: r.minX + 3, y: r.midY - label.size().height / 2)) }
        }
        if previewLayout != nil, let box { NSColor(JarasTheme.green).withAlphaComponent(0.18).setFill(); box.fill() }
    }
    override func draw(_ dirtyRect:NSRect) {
        let visible=visibleRect
        NSColor(JarasTheme.background).setFill();dirtyRect.fill()
        let first=max(0,Int((visible.minY-rulerHeight)/keyHeight)),last=min(127,Int((visible.maxY-rulerHeight)/keyHeight))
        if first<=last {for row in first...last {
            let note=127-row,black=[1,3,6,8,10].contains(note%12), y=rulerHeight+CGFloat(row)*keyHeight
            NSColor(white:black ? 0.105:0.145,alpha:1).setFill();CGRect(x:keyboardWidth,y:y,width:bounds.width-keyboardWidth,height:keyHeight).fill()
            if note%12==0 || keyHeight >= 5 {
                NSColor(white:note%12==0 ? 0.32:0.20,alpha:1).setFill();CGRect(x:keyboardWidth,y:y+keyHeight-0.5,width:bounds.width-keyboardWidth,height:0.5).fill()
            }
        }}
        let marks = projectRulerMarks(in: visible)
        for tick in marks where tick.drawsInGrid && tick.primary {
            let x = beatOrigin + sourceBeat(at: tick.time) * scale
            NSColor(JarasTheme.green).withAlphaComponent(0.48).setFill()
            CGRect(x: x, y: visible.minY, width: 1, height: visible.height).fill()
        }
        // The item's grid (1/16, triplet, dotted, swing) draws the subdivision lines,
        // thinned by powers of two so they stay at least 4 points apart.
        let step = grid.step
        if step > 0, step.isFinite, scale > 0 {
            var stride = 1
            while Double(stride) * step * Double(scale) < 4 && stride < 1 << 20 { stride *= 2 }
            let firstBeat = beat(CGPoint(x: visible.minX + keyboardWidth, y: 0)), lastBeat = beat(CGPoint(x: visible.maxX, y: 0))
            var index = max(0, Int(floor(firstBeat / step)) / stride * stride)
            NSColor(JarasTheme.green).withAlphaComponent(0.18).setFill()
            while index < Int.max - stride {
                let line = grid.line(index)
                if line > lastBeat { break }
                CGRect(x: beatOrigin + line * scale, y: visible.minY, width: 0.5, height: visible.height).fill()
                index += stride
            }
        }
        let bodyLeft = visible.minX + keyboardWidth
        let itemLeft = min(visible.maxX, max(bodyLeft, beatOrigin + sourceStart * scale))
        let itemRight = min(visible.maxX, max(itemLeft, beatOrigin + sourceEnd * scale))
        let bodyTop = visible.minY + rulerHeight
        let bodyHeight = max(0, visible.maxY - bodyTop)
        NSColor.white.withAlphaComponent(0.035).setFill()
        CGRect(x: itemLeft, y: bodyTop, width: itemRight - itemLeft, height: bodyHeight).fill()
        drawNotes(in: visible)
        NSColor.black.withAlphaComponent(0.25).setFill()
        CGRect(x: bodyLeft, y: bodyTop, width: max(0, itemLeft - bodyLeft), height: bodyHeight).fill()
        CGRect(x: itemRight, y: bodyTop, width: visible.maxX - itemRight, height: bodyHeight).fill()
        NSColor(JarasTheme.green).setFill()
        CGRect(x: beatOrigin + cursorBeat * scale, y: visible.minY, width: 1, height: visible.height).fill()
        if let box {NSColor(JarasTheme.green).withAlphaComponent(0.15).setFill();box.fill();NSColor(JarasTheme.green).setStroke();NSBezierPath(rect:box).stroke()}
        // Pin keyboard and ruler inside the native scroll viewport.
        NSColor(white:0.12,alpha:1).setFill();CGRect(x:visible.minX,y:visible.minY,width:keyboardWidth,height:visible.height).fill()
        if first<=last {
            let playing: Set<Int> = playbackActive
                ? Set(visibleNotes.lazy.filter { $0.start <= self.cursorBeat && self.cursorBeat < $0.end }.map(\.pitch)) : []
            drawPianoKeys(pitches: (127-last)...(127-first), lit: keyboardLit(playing))
        }
        NSColor(white:0.09,alpha:1).setFill();CGRect(x:visible.minX,y:visible.minY,width:visible.width,height:rulerHeight).fill()
        let labelAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.jarasMonospacedSystemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: NSColor(JarasTheme.green)
        ]
        for tick in marks {
            let x = beatOrigin + sourceBeat(at: tick.time) * scale
            NSColor(JarasTheme.green).withAlphaComponent(tick.primary ? 0.48 : 0.18).setFill()
            let height: CGFloat = tick.primary ? rulerHeight : 5
            CGRect(x: x, y: visible.minY + rulerHeight - height, width: 1, height: height).fill()
            if !tick.label.isEmpty {
                (tick.label as NSString).draw(at: CGPoint(x: x + 3, y: visible.minY + 5), withAttributes: labelAttributes)
            }
        }
        let cursorX=beatOrigin+CGFloat(cursorBeat)*scale
        if cursorX>=rulerRect.minX,cursorX<=rulerRect.maxX {
            NSColor(JarasTheme.green).setFill()
            let head=NSBezierPath();head.move(to:CGPoint(x:cursorX-5,y:visible.minY));head.line(to:CGPoint(x:cursorX+5,y:visible.minY));head.line(to:CGPoint(x:cursorX,y:visible.minY+7));head.close();head.fill()
        }
    }
    override func mouseDown(with event:NSEvent) {
        if pressKeyboard(event) { return }
        guard isEditable else { return }
        window?.makeFirstResponder(self)
        let p=point(event)
        if previewLayout == nil && rulerRect.contains(p) { rulerPress=p;rulerDragged=false;return }
        guard p.x>=visibleRect.minX+(previewLayout?.keys ?? keyboardWidth),p.y>=visibleRect.minY+(previewLayout?.ruler ?? rulerHeight) else{return}
        dragOrigin=p; originals=notes
        if let n=visibleNotes.reversed().first(where:{rect($0).contains(p)}) {
            if event.modifierFlags.contains(.command) {if selected.contains(n.id){selected.remove(n.id)}else{selected.insert(n.id)}}
            else if !selected.contains(n.id) {selected=[n.id]}
            let r=rect(n),edge=min(6,r.width/3)
            edit=p.x<=r.minX+edge ? .left(n.id):p.x>=r.maxX-edge ? .right(n.id):.move(n.id)
        } else if event.clickCount == 2 {
            if previewLayout != nil && !(sourceStart..<max(sourceStart,sourceEnd)).contains(beat(p)) { return }
            let n=MIDINote(start:grid.snap(beat(p),bypass:!snapEnabled || event.modifierFlags.contains(.shift)),length:grid.step,pitch:pitch(p),velocity:creationVelocity,channel:channelFilter == 0 ? channel : channelFilter)
            notes.append(n);selected=[n.id];edit = .create(n.id)
        } else {
            selected.removeAll(); edit = .select
        }
        selectionChanged(selected);needsDisplay=true
    }
    override func mouseDragged(with event:NSEvent) {
        if pressedKey != nil {
            let p = point(event)
            pressKey(keyboardPitch(at: CGPoint(x: min(max(p.x, keyboardLeft), keyboardLeft + keyboardKeysWidth - 1), y: p.y)))
            return
        }
        reportHover(point(event))
        if let press=rulerPress {
            let p=point(event)
            if abs(p.x-press.x)>3 || abs(p.y-press.y)>3 { rulerDragged=true }
            return
        }
        guard let edit else{return};autoscroll(with:event)
        let p=point(event),free = !snapEnabled || event.modifierFlags.contains(.shift),minimum=1.0/960
        switch edit {
        case .create(let id):
            if let i=notes.firstIndex(where:{$0.id==id}) {notes[i].length=max(minimum,grid.snap(beat(p),bypass:free)-notes[i].start);notes[i].pitch=pitch(p)}
        case .move(let id),.left(let id),.right(let id):
            guard let anchor=originals.first(where:{$0.id==id}) else{return}
            let raw = previewLayout == nil ? Double((p.x-dragOrigin.x)/scale) : beat(p)-beat(dragOrigin)
            let isRight:Bool;if case .right=edit {isRight=true}else{isRight=false}
            let base=isRight ? anchor.end:anchor.start
            var delta=grid.snap(base+raw,bypass:free)-base
            let chosen=originals.filter{selected.contains($0.id)}
            if case .move=edit {
                delta=max(delta,-(chosen.map(\.start).min() ?? 0))
                let pitchDelta=min(127-(chosen.map(\.pitch).max() ?? 127),max(-(chosen.map(\.pitch).min() ?? 0),pitch(p)-pitch(dragOrigin)))
                notes=originals.map { n in var v=n;if selected.contains(n.id){v.start+=delta;v.pitch+=pitchDelta};return v }
            } else if case .left=edit {
                delta=max(-(chosen.map(\.start).min() ?? 0),min(delta,(chosen.map(\.length).min() ?? 0)-minimum))
                notes=originals.map { n in var v=n;if selected.contains(n.id){v.start+=delta;v.length-=delta};return v }
            } else {
                delta=max(delta,minimum-(chosen.map(\.length).min() ?? minimum))
                notes=originals.map { n in var v=n;if selected.contains(n.id){v.length+=delta};return v }
            }
        case .select:
            box=CGRect(x:min(p.x,dragOrigin.x),y:min(p.y,dragOrigin.y),width:abs(p.x-dragOrigin.x),height:abs(p.y-dragOrigin.y))
            selected=Set(visibleNotes.filter{rect($0).intersects(box!)}.map(\.id));selectionChanged(selected)
        }
        needsDisplay=true
    }
    override func mouseUp(with event:NSEvent) {
        if pressedKey != nil { pressKey(nil); reportHover(point(event)); return }
        if let press=rulerPress {
            defer { rulerPress=nil;rulerDragged=false }
            let p=point(event)
            if isEditable,!rulerDragged,abs(p.x-press.x)<=3,abs(p.y-press.y)<=3,rulerRect.contains(p) {
                seekFromRuler(p,free:event.modifierFlags.contains(.shift))
            }
            return
        }
        if edit != nil,notes != originals {commit(notes)};edit=nil;box=nil;needsDisplay=true
    }
    override func rightMouseDown(with event: NSEvent) {
        let location = point(event)
        let keys = previewLayout?.keys ?? keyboardWidth
        let ruler = previewLayout?.ruler ?? rulerHeight
        guard isEditable, visibleRect.contains(location), location.x >= visibleRect.minX + keys,
              location.y >= visibleRect.minY + ruler else { return }
        window?.makeFirstResponder(self)
        contextPress = location
        dragOrigin = location
        originals = notes
    }
    override func rightMouseDragged(with event: NSEvent) {
        guard let press = contextPress, hypot(point(event).x - press.x, point(event).y - press.y) > 3 || edit != nil else { return }
        edit = .select
        mouseDragged(with: event)
    }
    override func rightMouseUp(with event: NSEvent) {
        defer { contextPress = nil; edit = nil; box = nil; needsDisplay = true }
        guard contextPress != nil, edit == nil, isEditable else { return }
        let location = point(event)
        let menu = NSMenu()
        menuActions.removeAll(keepingCapacity: true)
        func add(_ title: String, to menu: NSMenu, action: @escaping () -> Void) {
            let entry = NSMenuItem(title: JarasLocalization.string(title), action: #selector(runMIDIMenu(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = menuActions.count
            menuActions.append(action)
            menu.addItem(entry)
        }
        if let note = visibleNotes.reversed().first(where: { rect($0).contains(location) }) {
            if !selected.contains(note.id) { setSelection([note.id]) }
            add("Copy", to: menu) { [weak self] in self?.copySelection(cut: false) }
            add("Cut", to: menu) { [weak self] in self?.copySelection(cut: true) }
            menu.addItem(.separator())
            for (title, range, field) in [("Velocity", 1...127, \MIDINote.velocity), ("Channel", 1...16, \MIDINote.channel)] {
                let entry = NSMenuItem(title: JarasLocalization.string(title), action: nil, keyEquivalent: "")
                let values = NSMenu()
                for value in range {
                    add(String(value), to: values) { [weak self] in self?.setSelectionValue(field, value: value) }
                }
                entry.submenu = values
                menu.addItem(entry)
            }
        } else if MIDINoteClipboard.hasNotes {
            let start = grid.snap(beat(location), bypass: !snapEnabled || event.modifierFlags.contains(.shift))
            add("Paste", to: menu) { [weak self] in self?.pasteNotes(at: start) }
        }
        if menu.numberOfItems > 0 { menu.popUp(positioning: nil, at: location, in: self) }
    }
    @objc private func runMIDIMenu(_ sender: NSMenuItem) {
        guard isEditable, menuActions.indices.contains(sender.tag) else { return }
        menuActions[sender.tag]()
    }
    private func setSelection(_ ids: Set<UUID>) {
        selected = ids.intersection(visibleNotes.map(\.id))
        selectionChanged(selected)
        needsDisplay = true
    }
    func copySelection(cut: Bool) {
        let chosen = visibleNotes.filter { selected.contains($0.id) }
        guard !chosen.isEmpty else { return }
        MIDINoteClipboard.copy(chosen)
        if cut {
            let ids = Set(chosen.map(\.id))
            notes.removeAll { ids.contains($0.id) }
            setSelection([])
            commit(notes)
        }
    }
    func setSelectionValue(_ field: WritableKeyPath<MIDINote, Int>, value: Int) {
        let next = notes.map { note in
            guard selected.contains(note.id) else { return note }
            var note = note
            note[keyPath: field] = value
            return note
        }
        guard next != notes else { return }
        notes = next
        setSelection(selected)
        commit(notes)
    }
    func pasteNotes(at start: Double) {
        let added = MIDINoteClipboard.paste(at: max(0, start))
        guard !added.isEmpty else { return }
        notes += added
        setSelection(Set(added.map(\.id)))
        commit(notes)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if trackingAreas.isEmpty {
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited,
                .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self))
        }
    }
    func pointerCursor(at point: CGPoint) -> NSCursor {
        let area = visibleRect
        let keys = previewLayout?.keys ?? keyboardWidth
        guard area.contains(point), point.x >= area.minX + keys else { return .arrow }
        let ruler = previewLayout?.ruler ?? rulerHeight
        if point.y < area.minY + ruler { return .pointingHand }
        guard isEditable else { return .arrow }
        guard let note = visibleNotes.reversed().first(where: { rect($0).contains(point) }) else { return .crosshair }
        let noteRect = rect(note)
        let edge = min(6, noteRect.width / 3)
        return point.x <= noteRect.minX + edge || point.x >= noteRect.maxX - edge ? .resizeLeftRight : .openHand
    }
    var auditionTrack: UUID?
    var playbackActive = false
    /// Keys lit by playback in the preview, where SwiftUI owns the notes.
    var litPitches: Set<Int> = [] { didSet { needsDisplay = true } }
    private var pressedKey: (pitch: Int, track: UUID?)?
    private var keyboardLeft: CGFloat { visibleRect.minX }
    private var keyboardKeysWidth: CGFloat { previewLayout == nil ? keyboardWidth - 1 : 40 }
    private func keyRowTop(_ pitch: Int) -> CGFloat {
        if let v = previewLayout { return v.ruler + (Double(127 - pitch) - v.topPitch) * keyHeight }
        return rulerHeight + CGFloat(127 - pitch) * keyHeight
    }
    func keyboardLit(_ playing: Set<Int>) -> Set<Int> {
        guard let pressedKey else { return playing }
        return playing.union([pressedKey.pitch])
    }
    func drawPianoKeys(pitches: ClosedRange<Int>, lit: Set<Int>) {
        let piano = MIDIPianoKeyboard.keys(pitches: pitches, keyHeight: keyHeight, x: keyboardLeft,
                                           width: keyboardKeysWidth, rowTop: keyRowTop)
        let green = NSColor(JarasTheme.green)
        let separator = min(1, max(0.5, keyHeight / 4))
        for key in piano.white {
            (lit.contains(key.pitch) ? green : NSColor(white: 0.82, alpha: 1)).setFill(); key.rect.fill()
            NSColor(white: 0.35, alpha: 1).setFill()
            CGRect(x: key.rect.minX, y: key.rect.minY, width: key.rect.width, height: separator).fill()
        }
        let radius = min(2, keyHeight / 4)
        let litBlack = green.blended(withFraction: 0.3, of: .black) ?? green
        for key in piano.black {
            (lit.contains(key.pitch) ? litBlack : NSColor(white: 0.08, alpha: 1)).setFill()
            NSBezierPath(roundedRect: key.rect, xRadius: radius, yRadius: radius).fill()
        }
        guard MIDIPianoKeyboard.showsLabels(keyHeight: keyHeight) else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.jarasSystemFont(ofSize: keyHeight >= 5 ? (previewLayout == nil ? 10 : 9) : 7, weight: .semibold),
            .foregroundColor: NSColor.black]
        for key in piano.white where key.pitch % 12 == 0 {
            let label = "C\(key.pitch / 12 - 1)" as NSString, size = label.size(withAttributes: attributes)
            label.draw(at: CGPoint(x: key.rect.maxX - size.width - 3, y: key.rect.midY - size.height / 2), withAttributes: attributes)
        }
    }
    /// Like a real keyboard: past the black keys' depth a row belongs to the white key.
    private func keyboardPitch(at p: CGPoint) -> Int {
        let row = pitch(p)
        guard MIDIPianoKeyboard.isBlack(row), p.x - keyboardLeft >= keyboardKeysWidth * MIDIPianoKeyboard.blackDepth else { return row }
        let piano = MIDIPianoKeyboard.keys(pitches: max(0, row - 1)...min(127, row + 1), keyHeight: keyHeight,
                                           x: keyboardLeft, width: keyboardKeysWidth, rowTop: keyRowTop)
        return piano.white.first { $0.pitch != row && $0.rect.minY <= p.y && p.y < $0.rect.maxY }?.pitch ?? row
    }
    private func isOnKeyboard(_ p: CGPoint) -> Bool {
        p.x >= keyboardLeft && p.x < keyboardLeft + (previewLayout?.keys ?? keyboardWidth)
            && p.y >= visibleRect.minY + (previewLayout?.ruler ?? rulerHeight) && visibleRect.contains(p)
    }
    private func pressKey(_ pitch: Int?) {
        guard pressedKey?.pitch != pitch else { return }
        if let old = pressedKey, let track = old.track { StemAudioPlayback.shared.releaseAuditionNote(track, note: UInt8(old.pitch)) }
        pressedKey = nil
        if let pitch {
            // The key always lights; it sounds when a track is available.
            pressedKey = (pitch, auditionTrack)
            if let track = auditionTrack {
                StemAudioPlayback.shared.auditionNote(track, note: UInt8(pitch), velocity: UInt8(clamping: creationVelocity),
                                                      channel: channelFilter == 0 ? max(1, channel) : channelFilter)
            }
        }
        if let pitch { hoverNote?.set(pitch) }
        needsDisplay = true
    }
    /// Starts playing a key; drags keep playing the key under the pointer.
    func pressKeyboard(_ event: NSEvent) -> Bool {
        let p = point(event)
        guard window?.attachedSheet == nil, isOnKeyboard(p) else { return false }
        pressKey(keyboardPitch(at: p))
        return true
    }
    var hoverNote: MIDIHoverNote?
    /// The key row under the pointer, over the keyboard or the note grid.
    func reportHover(_ location: CGPoint?) {
        guard let hoverNote else { return }
        guard let location, visibleRect.contains(location),
              location.y >= visibleRect.minY + (previewLayout?.ruler ?? rulerHeight) else { hoverNote.set(nil); return }
        hoverNote.set(pitch(location))
    }
    private func updateHoverCursor(_ event: NSEvent) {
        guard window?.isKeyWindow == true, window?.attachedSheet == nil,
              !isHiddenOrHasHiddenAncestor, !NativeTimelineInputGate.shared.isBlocked(window) else {
            releaseHoverCursor()
            reportHover(nil)
            return
        }
        let location = point(event)
        reportHover(location)
        guard visibleRect.contains(location) else {
            releaseHoverCursor()
            return
        }
        let cursor = pointerCursor(at: location)
        hoverCursor = cursor
        if NSCursor.current !== cursor { cursor.set() }
    }
    @objc private func releaseHoverCursor() {
        if let hoverCursor, hoverCursor !== NSCursor.arrow, NSCursor.current === hoverCursor {
            NSCursor.arrow.set()
        }
        hoverCursor = nil
    }
    override func cursorUpdate(with event: NSEvent) { updateHoverCursor(event) }
    override func mouseMoved(with event: NSEvent) { updateHoverCursor(event) }
    override func mouseEntered(with event: NSEvent) { updateHoverCursor(event) }
    override func mouseExited(with event: NSEvent) { releaseHoverCursor(); reportHover(nil) }
    override func keyDown(with event:NSEvent) {
        guard isEditable else { return }
        if event.keyCode==51 || event.keyCode==117 {
            let before=notes
            notes.removeAll{selected.contains($0.id) && (channelFilter == 0 || $0.channel == channelFilter)}
            selected=[];selectionChanged(selected);if notes != before {commit(notes)};needsDisplay=true;return
        }
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "a":selected=Set(visibleNotes.map(\.id));selectionChanged(selected);needsDisplay=true;return
            case "c": copySelection(cut: false); return
            case "x": copySelection(cut: true); return
            case "v": pasteNotes(at: grid.snap(max(sourceStart, cursorBeat), bypass: !snapEnabled)); return
            case "z":if event.modifierFlags.contains(.shift){redoEdit()}else{undoEdit()};return
            default:break
            }
        }
        if event.keyCode==53,rulerPress != nil {rulerPress=nil;rulerDragged=false;return}
        if event.keyCode==53, edit != nil {notes=originals;edit=nil;box=nil;needsDisplay=true;return}
        super.keyDown(with:event)
    }
}
#endif

#if os(iOS)
private struct MIDIPreviewInput: View {
    let controls: MIDIPreviewEditorControls
    let clip: AudioClip?
    let segments: [AudioClip]
    var lit: Set<Int> = []
    let cursor, left, pixelsPerSecond, topPitch: Double
    let keys, ruler: CGFloat
    let zoomAt: (Double, CGFloat) -> Void
    let scroll: (CGPoint) -> Void
    let click: (CGPoint, UIKeyModifierFlags) -> Void

    @State private var gesture: NoteDrag?
    @State private var panOffset = CGSize.zero
    @State private var pressedKey: (pitch: Int, track: UUID?)?
    private func rowTop(_ pitch: Int) -> CGFloat { ruler + (Double(127 - pitch) - topPitch) * controls.height }
    private func keyPitch(at point: CGPoint) -> Int {
        MIDIPianoKeyboard.pitch(at: point, row: pitch(at: point.y), keyHeight: controls.height, width: 40, rowTop: rowTop)
    }
    /// Lights and plays a keyboard key on the selected track; nil releases it.
    private func pressKey(_ pitch: Int?) {
        guard pressedKey?.pitch != pitch else { return }
        if let old = pressedKey, let track = old.track { StemAudioPlayback.shared.releaseAuditionNote(track, note: UInt8(old.pitch)) }
        pressedKey = nil
        guard let pitch else { return }
        pressedKey = (pitch, controls.auditionTrack)
        if let track = controls.auditionTrack {
            StemAudioPlayback.shared.auditionNote(track, note: UInt8(pitch), velocity: UInt8(clamping: controls.velocity),
                                                  channel: max(1, controls.filter))
        }
        controls.hoverNote?.set(pitch)
    }

    private struct NoteDrag {
        enum Edge { case move, start, end }
        let original: [MIDINote]
        var draft: [MIDINote]
        let selection: Set<UUID>
        let anchor: MIDINote
        let edge: Edge
    }

    private var notes: [MIDINote] {
        (gesture?.draft ?? clip?.midi?.notes ?? []).filter { controls.filter == 0 || $0.channel == controls.filter }
    }
    private func time(at x: CGFloat) -> Double { left + (x - keys) / pixelsPerSecond }
    private func sourceBeat(at time: Double) -> Double {
        guard let segment = segments.last(where: { $0.startTime <= time }) ?? clip,
              let midi = clip?.midi else { return 0 }
        return (segment.sourceOffset + (time - segment.startTime) * segment.audioRate) * midi.sourceBPM / 60
    }
    private func x(for beat: Double) -> CGFloat {
        guard let midi = clip?.midi else { return keys }
        let source = beat * 60 / midi.sourceBPM
        guard let segment = segments.last(where: { $0.sourceOffset <= source }) ?? clip else { return keys }
        return keys + (segment.startTime + (source - segment.sourceOffset) / segment.audioRate - left) * pixelsPerSecond
    }
    private func pitch(at y: CGFloat) -> Int {
        min(127, max(0, 127 - Int(floor((y - ruler) / controls.height + topPitch))))
    }
    private func noteRect(_ note: MIDINote) -> CGRect {
        let xStart = x(for: note.start)
        let inset = MIDIPianoLimits.noteInset(controls.height)
        return CGRect(x: xStart, y: ruler + (Double(127 - note.pitch) - topPitch) * controls.height + inset,
                      width: max(2, x(for: note.end) - xStart), height: max(1, controls.height - 2 * inset))
    }
    private func hit(_ location: CGPoint) -> MIDINote? {
        guard location.x >= keys, location.y >= ruler else { return nil }
        return notes.last { noteRect($0).contains(location) }
    }
    private func tap(_ location: CGPoint, count: Int, flags: UIKeyModifierFlags) {
        if location.x < keys, location.y >= ruler {
            // A tap plays a short note; a held drag keeps playing (see drag).
            let pitch = keyPitch(at: location)
            pressKey(pitch)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if pressedKey?.pitch == pitch { pressKey(nil) } }
            return
        }
        guard location.x >= keys else { return }
        if location.y >= ruler { controls.hoverNote?.set(pitch(at: location.y)) }
        guard count == 2 else {
            if let note = hit(location) {
                controls.select(controls.selected.contains(note.id) ? controls.selected.subtracting([note.id]) : controls.selected.union([note.id]))
            } else {
                controls.select([])
                click(location, flags)
            }
            return
        }
        guard location.y >= ruler, hit(location) == nil, let clip, let midi = clip.midi else { return }
        let position = time(at: location.x)
        guard clip.startTime <= position, position < clip.startTime + clip.duration else { return }
        let note = MIDINote(start: max(0, midi.grid.snap(sourceBeat(at: position), bypass: !controls.snapEnabled || flags.contains(.shift))), length: midi.grid.step,
                            pitch: pitch(at: location.y), velocity: controls.velocity, channel: max(1, controls.filter))
        controls.commit(midi.notes + [note])
        controls.select([note.id])
    }
    private func drag(from start: CGPoint, to location: CGPoint, flags: UIKeyModifierFlags) {
        if start.x < keys, start.y >= ruler {
            pressKey(keyPitch(at: CGPoint(x: min(max(location.x, 0), 39), y: location.y)))
            return
        }
        if location.y >= ruler { controls.hoverNote?.set(pitch(at: location.y)) }
        if gesture == nil, let note = hit(start), let midi = clip?.midi {
            let rect = noteRect(note)
            let edge = min(10, rect.width / 3)
            let selection = controls.selected.contains(note.id) ? controls.selected : [note.id]
            gesture = NoteDrag(original: midi.notes, draft: midi.notes, selection: selection, anchor: note,
                               edge: start.x <= rect.minX + edge ? .start :
                                    start.x >= rect.maxX - edge ? .end : .move)
            controls.select(selection)
        }
        guard var editing = gesture, let grid = clip?.midi?.grid else {
            scroll(CGPoint(x: (location.x - start.x) - panOffset.width, y: (location.y - start.y) - panOffset.height))
            panOffset = CGSize(width: location.x - start.x, height: location.y - start.y)
            return
        }
        let offset = sourceBeat(at: time(at: location.x)) - sourceBeat(at: time(at: start.x))
        let anchor = editing.edge == .end ? editing.anchor.end : editing.anchor.start
        let amount = grid.snap(anchor + offset, bypass: !controls.snapEnabled || flags.contains(.shift)) - anchor
        let chosen = editing.original.filter { editing.selection.contains($0.id) }
        let earliest = chosen.map(\.start).min() ?? 0
        let shortest = chosen.map(\.length).min() ?? 0
        let pitchOffset = pitch(at: location.y) - pitch(at: start.y)
        let pitchDelta = min(127 - (chosen.map(\.pitch).max() ?? 127), max(-(chosen.map(\.pitch).min() ?? 0), pitchOffset))
        editing.draft = editing.original.map { original in
            guard editing.selection.contains(original.id) else { return original }
            var note = original
            switch editing.edge {
            case .move: note.start += max(-earliest, amount); note.pitch += pitchDelta
            case .start:
                let delta = max(-earliest, min(amount, shortest - 1.0 / 960))
                note.start += delta
                note.length -= delta
            case .end: note.length += max(1.0 / 960 - shortest, amount)
            }
            return note
        }
        gesture = editing
    }

    private func noteMenu(at location: CGPoint) -> UIMenu? {
        guard let clip, let midi = clip.midi, location.x >= keys, location.y >= ruler else { return nil }
        if let note = hit(location) {
            let targets = controls.selected.contains(note.id) ? controls.selected : [note.id]
            let chosen = notes.filter { targets.contains($0.id) }
            let ids = Set(chosen.map(\.id))
            controls.select(ids)
            let copy = UIAction(title: JarasLocalization.string("Copy")) { _ in MIDINoteClipboard.copy(chosen) }
            let cut = UIAction(title: JarasLocalization.string("Cut")) { _ in
                MIDINoteClipboard.copy(chosen)
                controls.commit(midi.notes.filter { !ids.contains($0.id) })
                controls.select([])
            }
            func values(_ title: String, _ range: ClosedRange<Int>, _ key: WritableKeyPath<MIDINote, Int>) -> UIMenu {
                UIMenu(title: JarasLocalization.string(title), children: range.map { value in
                    UIAction(title: String(value)) { _ in
                        let changed = midi.notes.map { original in
                            guard ids.contains(original.id) else { return original }
                            var note = original
                            note[keyPath: key] = value
                            return note
                        }
                        controls.commit(changed)
                        controls.select(ids.intersection(changed.filter { controls.filter == 0 || $0.channel == controls.filter }.map(\.id)))
                    }
                })
            }
            return UIMenu(children: [copy, cut, values("Velocity", 1...127, \.velocity), values("Channel", 1...16, \.channel)])
        }
        let time = time(at: location.x)
        guard MIDINoteClipboard.hasNotes, time >= clip.startTime, time < clip.startTime + clip.duration else { return nil }
        let start = midi.grid.snap(sourceBeat(at: time), bypass: !controls.snapEnabled)
        return UIMenu(children: [UIAction(title: JarasLocalization.string("Paste")) { _ in
            let added = MIDINoteClipboard.paste(at: start)
            controls.commit(midi.notes + added)
            controls.select(Set(added.filter { controls.filter == 0 || $0.channel == controls.filter }.map(\.id)))
        }])
    }

    var body: some View {
        Canvas { graphics, size in
            var context = graphics
            context.clip(to: Path(CGRect(x: keys, y: ruler, width: max(0, size.width - keys), height: max(0, size.height - ruler))))
            for note in notes {
                let bounds = noteRect(note)
                guard bounds.intersects(CGRect(origin: .zero, size: size)) else { continue }
                let path = Path(roundedRect: bounds, cornerRadius: min(2, bounds.height / 2))
                context.fill(path, with: .color(MIDINoteColor.color(pitch: note.pitch).opacity(controls.selected.contains(note.id) ? 1 : 0.7)))
                if controls.selected.contains(note.id) { context.stroke(path, with: .color(.white), lineWidth: 1) }
                RecordingPreviewTake.drawNoteLabel(in: &context, rect: bounds, pitch: note.pitch, velocity: note.velocity)
            }
            // Pressed and playing keys light up over the preview's keyboard.
            var keyboard = graphics
            keyboard.clip(to: Path(CGRect(x: 0, y: ruler, width: keys, height: max(0, size.height - ruler))))
            let highest = min(127, 127 - Int(topPitch))
            let lowest = max(0, highest - Int(ceil(size.height / max(1, controls.height))))
            MIDIPianoKeyboard.draw(in: &keyboard, pitches: lowest...max(lowest, highest), keyHeight: controls.height,
                                   lit: pressedKey.map { lit.union([$0.pitch]) } ?? lit, rowTop: rowTop)
        }
        .background(GeometryReader { geometry in
            Color.clear
                .onAppear { controls.keyFit.report(geometry.size.height - ruler) }
                .onChange(of: geometry.size.height) { controls.keyFit.report($0 - ruler) }
        })
        .overlay {
            MIDIPreviewTouchSurface(tap: tap, move: drag, finish: { committed in
                pressKey(nil)
                if committed, let gesture, gesture.draft != gesture.original { controls.commit(gesture.draft) }
                gesture = nil
                panOffset = .zero
            }, zoom: { factor, location in
                let next = min(MIDIPianoLimits.zoom.upperBound, max(MIDIPianoLimits.zoom.lowerBound, controls.zoom * factor))
                zoomAt(next, location.x)
            }, menu: noteMenu)
        }
        .onChange(of: clip?.id) { _ in gesture = nil; panOffset = .zero }
        .onDrop(of: [UTType(exportedAs: LibraryMIDIChord.transferType)], isTargeted: nil) { providers in
            guard clip != nil, let provider = providers.first else { return false }
            let insert = controls.insertChord
            provider.loadDataRepresentation(forTypeIdentifier: LibraryMIDIChord.transferType) { data, _ in
                guard let data, let name = String(data: data, encoding: .utf8) else { return }
                DispatchQueue.main.async {
                    if let chord = LibraryMIDIChord.catalog.first(where: { $0.name == name }) { _ = insert(chord) }
                }
            }
            return true
        }
    }
}

private struct MIDIPreviewTouchSurface: UIViewRepresentable {
    let tap: (CGPoint, Int, UIKeyModifierFlags) -> Void
    let move: (CGPoint, CGPoint, UIKeyModifierFlags) -> Void
    let finish: (Bool) -> Void
    let zoom: (CGFloat, CGPoint) -> Void
    let menu: (CGPoint) -> UIMenu?

    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ view: Surface, context: Context) { view.actions = self }

    final class Surface: UIView, UIContextMenuInteractionDelegate {
        var actions: MIDIPreviewTouchSurface?
        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(didTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            let singleTap = UITapGestureRecognizer(target: self, action: #selector(didTap(_:)))
            singleTap.require(toFail: doubleTap)
            addGestureRecognizer(singleTap)
            addGestureRecognizer(doubleTap)
            let pan = UIPanGestureRecognizer(target: self, action: #selector(didPan(_:)))
            pan.maximumNumberOfTouches = 1
            addGestureRecognizer(pan)
            addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(didPinch(_:))))
            addInteraction(UIContextMenuInteraction(delegate: self))
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        @objc private func didTap(_ recognizer: UITapGestureRecognizer) {
            actions?.tap(recognizer.location(in: self), recognizer.numberOfTapsRequired, recognizer.modifierFlags)
        }
        @objc private func didPan(_ recognizer: UIPanGestureRecognizer) {
            switch recognizer.state {
            case .began, .changed, .ended:
                let point = recognizer.location(in: self)
                let moved = recognizer.translation(in: self)
                actions?.move(CGPoint(x: point.x - moved.x, y: point.y - moved.y), point, recognizer.modifierFlags)
                if recognizer.state == .ended { actions?.finish(true) }
            case .cancelled, .failed: actions?.finish(false)
            default: break
            }
        }
        @objc private func didPinch(_ recognizer: UIPinchGestureRecognizer) {
            if recognizer.state == .ended { actions?.zoom(recognizer.scale, recognizer.location(in: self)) }
        }
        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            guard let menu = actions?.menu(location) else { return nil }
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
        }
    }
}

private struct MIDIPreviewScrollBar: View {
    let vertical: Bool
    let position, first, last, visible, step: Double
    let changed: (Double) -> Void
    var body: some View {
        GeometryReader { geometry in
            let length = vertical ? geometry.size.height : geometry.size.width
            let thumb = max(16, length * min(1, visible / max(visible, last - first)))
            let travel = max(1, length - thumb)
            let span = max(0, last - first - visible)
            let offset = travel * (span > 0 ? min(1, max(0, (position - first) / span)) : 0)
            ZStack(alignment: .topLeading) {
                Rectangle().fill(Color(white: 0.16))
                Capsule().fill(Color(white: 0.40))
                    .frame(width: vertical ? 6 : thumb, height: vertical ? thumb : 6)
                    .offset(x: vertical ? 3 : offset, y: vertical ? offset : 3)
            }.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    let pointer = vertical ? drag.location.y : drag.location.x
                    changed(first + span * min(1, max(0, (pointer - thumb / 2) / travel)))
                })
                .accessibilityLabel(vertical ? "MIDI Preview pitch" : "MIDI Preview time")
                .accessibilityAdjustableAction { direction in
                    changed(min(first + span, max(first, position + (direction == .increment ? step : -step))))
                }
        }
    }
}
#endif

#if os(iOS)
struct IpadWorkspaceFloatingPanel<Content: View>: View {
    @Environment(\.ipadWorkspaceCoordinateSpace) private var coordinateSpace
    let title: String
    var minimumHeight: CGFloat = 200
    var dock: (() -> Void)? = nil
    let close: () -> Void
    var preferredSize: CGSize? = nil
    var placementOffset: CGFloat = 0
    var activate: (() -> Void)? = nil
    var resizesWidth = false
    @ViewBuilder let content: () -> Content
    @State private var position = CGPoint(x: 24, y: 82)
    @State private var width: CGFloat?
    @State private var height: CGFloat?
    @State private var placed = false
    @GestureState private var movement = CGSize.zero
    @GestureState private var resize = CGSize.zero

    var body: some View {
        GeometryReader { viewport in
            let minimumWidth = min(preferredSize?.width ?? 920, viewport.size.width)
            let baseWidth = width ?? minimumWidth
            let currentWidth = min(viewport.size.width, max(minimumWidth, baseWidth + resize.width))
            let baseHeight = height ?? preferredSize?.height ?? 340
            let currentHeight = min(viewport.size.height, max(minimumHeight, baseHeight + resize.height))
            let xLimit = max(0, viewport.size.width - currentWidth)
            let yLimit = max(0, viewport.size.height - currentHeight)
            VStack(spacing: 0) {
                HStack {
                    Text(verbatim: title).font(.jarasHeadline)
                    Spacer()
                    if let dock {
                        Button(action: dock) { Image(systemName: "pin.fill").frame(width: 36, height: 36) }.accessibilityLabel("Indexar")
                    }
                    Button(action: close) { Image(systemName: "xmark").frame(width: 36, height: 36) }.accessibilityLabel("Close")
                }.padding(.horizontal, 10).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 5, coordinateSpace: coordinateSpace)
                        .updating($movement) { drag, value, _ in value = drag.translation }
                        .onChanged { _ in activate?() }
                        .onEnded { drag in
                            position.x = min(xLimit, max(0, position.x + drag.translation.width))
                            position.y = min(yLimit, max(0, position.y + drag.translation.height))
                        })
                Divider()
                content().frame(maxWidth: .infinity, maxHeight: .infinity)
                ZStack(alignment: .trailing) {
                    Capsule().fill(JarasTheme.secondary).frame(width: 48, height: 3)
                        .frame(maxWidth: .infinity).frame(height: resizesWidth ? 24 : 16)
                        .contentShape(Rectangle())
                        .gesture(resizeGesture(horizontal: false, base: CGSize(width: baseWidth, height: baseHeight),
                                               minimumWidth: minimumWidth, viewport: viewport.size))
                        .accessibilityLabel(Text("Resize \(title)"))
                    if resizesWidth {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.jarasSystem(size: 11, weight: .semibold))
                            .foregroundStyle(JarasTheme.secondary)
                            .frame(width: 34, height: 24)
                            .contentShape(Rectangle())
                            .gesture(resizeGesture(horizontal: true, base: CGSize(width: baseWidth, height: baseHeight),
                                                   minimumWidth: minimumWidth, viewport: viewport.size))
                            .accessibilityLabel("Resize plugin window")
                    }
                }
            }.frame(width: currentWidth, height: currentHeight)
                .background(JarasTheme.panel)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .shadow(color: .black.opacity(0.4), radius: 10)
                .buttonStyle(.plain)
                .background { if activate != nil { IpadFloatingPanelInput() } }
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { activate?() })
                .onAppear {
                    guard !placed else { return }
                    placed = true
                    position.x += placementOffset
                    position.y += placementOffset
                }
                .offset(x: min(xLimit, max(0, position.x + movement.width)),
                        y: min(yLimit, max(0, position.y + movement.height)))
        }
    }

    private func resizeGesture(horizontal: Bool, base: CGSize, minimumWidth: CGFloat, viewport: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: coordinateSpace)
            .updating($resize) { drag, value, _ in
                value = CGSize(width: horizontal ? drag.translation.width : 0, height: drag.translation.height)
            }
            .onChanged { _ in activate?() }
            .onEnded { drag in
                if horizontal { width = min(viewport.width, max(minimumWidth, base.width + drag.translation.width)) }
                height = min(viewport.height, max(minimumHeight, base.height + drag.translation.height))
            }
    }
}
#endif
