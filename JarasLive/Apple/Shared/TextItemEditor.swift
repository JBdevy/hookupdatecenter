import SwiftUI

private struct EditTextItemKey: EnvironmentKey {
    static let defaultValue = EnvironmentAction<UUID>.none
}
private struct GridInteractionBlockedKey: EnvironmentKey {
    static let defaultValue = false
}
extension EnvironmentValues {
    var gridInteractionBlocked: Bool {
        get { self[GridInteractionBlockedKey.self] }
        set { self[GridInteractionBlockedKey.self] = newValue }
    }
    var editTextItem: EnvironmentAction<UUID> {
        get { self[EditTextItemKey.self] }
        set { self[EditTextItemKey.self] = newValue }
    }
}

/// The draft stays in the editor until Apply; transport updates never write it.
struct TextItemEditor: View {
    static let editingFontSize: CGFloat = 22
    let apply: (String) -> Bool
    let close: () -> Void
    private let showHeader: Bool
    private let semitones: Int
    @State private var draft: String
    @State private var secondDraft: String
    @State private var twoColumns: Bool
    @State private var confirmRemoveColumn = false
    init(text: String, showHeader: Bool = true, semitones: Int = 0, apply: @escaping (String) -> Bool, close: @escaping () -> Void) {
        self.apply = apply; self.close = close; self.showHeader = showHeader; self.semitones = semitones
        let columns = ItemTextColors.columns(text)
        _draft = State(initialValue: columns[0])
        _secondDraft = State(initialValue: columns.count == 2 ? columns[1] : "")
        _twoColumns = State(initialValue: columns.count == 2)
    }
    private func confirm() {
        if apply(twoColumns ? ItemTextColors.encodeColumns([draft, secondDraft]) : draft) { close() }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showHeader { HStack {
                Text("Text Editor").font(.jarasHeadline)
                Spacer()
                Button(action: close) { Image(systemName: "xmark").frame(width: 32, height: 32).contentShape(Rectangle()) }
                    .buttonStyle(.plain).accessibilityLabel("Cancel")
            } }
            HStack(spacing: 10) {
                Button(LocalizedStringKey(twoColumns ? "2 columns" : "Default text layout")) {
                    if twoColumns && !ItemTextColors.plain(secondDraft).isEmpty { confirmRemoveColumn = true }
                    else { twoColumns.toggle() }
                }.buttonStyle(.bordered)
                TeleprompterChordHelpButton()
            }
            HStack(spacing: 12) {
                columnEditor($draft)
                if twoColumns { columnEditor($secondDraft) }
            }
            HStack {
                Spacer()
                Text("\(ItemTextColors.plain(draft).unicodeScalars.count + (twoColumns ? ItemTextColors.plain(secondDraft).unicodeScalars.count : 0))")
                    .monospacedDigit()
                Text("characters")
            }.font(.jarasCaption).foregroundStyle(JarasTheme.secondary)
            Text("Command+Enter to apply; Enter for a new line.").font(.jarasCaption).foregroundStyle(JarasTheme.secondary)
            HStack {
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Apply", action: confirm).keyboardShortcut(.return, modifiers: .command)
            }.buttonStyle(.bordered)
        }.padding(18).frame(width: 700)
            .background(JarasTheme.panel).foregroundStyle(JarasTheme.text)
            .alert("Return to Default?", isPresented: $confirmRemoveColumn) {
                Button("Cancel", role: .cancel) {}
                Button("Remove second column", role: .destructive) { secondDraft = ""; twoColumns = false }
            } message: { Text("The text in the second column must be removed to continue.") }
    }
    private func columnEditor(_ text: Binding<String>) -> some View {
        TeleprompterChordEditorPreview(draft: text.wrappedValue, semitones: semitones) {
            #if os(macOS)
            TextItemNotepad(text: text, apply: confirm, cancel: close)
            #else
            NativeFullLyricsInput(text: text, outlineStanzas: false)
            #endif
        }
        .frame(height: 180)
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(JarasTheme.line, lineWidth: 1).allowsHitTesting(false))
    }
}

struct TeleprompterChordEditorPreview<Editor: View>: View {
    let draft: String
    let semitones: Int
    @ViewBuilder let editor: () -> Editor

    var body: some View {
        VStack(spacing: 0) {
            editor().frame(maxHeight: .infinity)
            if ItemTextColors.plain(draft).contains("{") {
                Rectangle().fill(JarasTheme.line).frame(height: 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "Prévia").font(.jarasCaption).foregroundStyle(JarasTheme.secondary)
                    ScrollView {
                        ItemTextColors.view(TeleprompterChordNotation.render(draft, semitones: semitones), fallback: JarasTheme.text)
                            .font(.jarasSystem(size: 13)).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(height: 57)
            }
        }
    }
}

struct TeleprompterChordHelpButton: View {
    #if os(macOS)
    @StateObject private var help = MacTeleprompterChordHelp()
    #else
    @State private var showingHelp = false
    #endif

    var body: some View {
        #if os(macOS)
        Button { help.present() } label: { Text(verbatim: "Modo cifra") }
            .buttonStyle(.bordered)
            .background { MacTeleprompterChordHelpAnchor(help: help).allowsHitTesting(false) }
        #else
        Button { showingHelp = true } label: { Text(verbatim: "Modo cifra") }
            .buttonStyle(.bordered)
            .sheet(isPresented: $showingHelp) {
                VStack(alignment: .leading, spacing: 12) {
                    ScrollView {
                        TeleprompterChordInstructions()
                    }
                    TeleprompterChordHelpClose { showingHelp = false }
                }
                .padding(20)
                .frame(idealWidth: 440, maxWidth: 480)
                .background(JarasTheme.panel)
                .foregroundStyle(JarasTheme.text)
                .presentationDetents([.medium, .large])
            }
        #endif
    }
}

private struct TeleprompterChordInstructions: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "Sistema de cifras").font(.jarasHeadline)
            Text(verbatim: "Escreva as notas entre chaves, no meio da letra ou na pista de cifras. Use C, D, E, F, G, A ou B, com # ou b quando precisar, e separe as notas por espaços.")
            Text(verbatim: "{C# D# G}    {Db Eb Gb}").font(.system(.body, design: .monospaced))
            Text(verbatim: "As cifras válidas aparecem sem chaves e mantêm a cor escolhida na prévia do editor, no grid e no Teleprompter. Se houver algo além das notas aceitas, como {C7}, o texto continua entre chaves.")
            Text(verbatim: "No editor e no grid, a prévia usa o Tuner da região onde o item começa. Na projeção, vale o Tuner da região exibida. Com +1, D# vira E. Com −2, G vira F. As cifras com # usam sustenidos e as com b usam bemóis quando a nota transposta precisa de um acidente.")
            Text(verbatim: "O texto salvo mantém as cifras originais.")
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct TeleprompterChordHelpClose: View {
    let close: () -> Void

    var body: some View {
        HStack {
            Spacer()
            Button(action: close) { Text(verbatim: "Fechar") }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.cancelAction)
        }
    }
}

#if os(macOS)
import AppKit

/// The text editors are hosted inside AppKit panels. Attach the help to the
/// actual editor window so macOS doesn't have to infer the sheet's viewport
/// from the SwiftUI button that opened it.
@MainActor private final class MacTeleprompterChordHelp: ObservableObject {
    weak var anchor: NSView?
    private var panel: NSPanel?

    func present() {
        guard panel == nil, let editor = anchor?.window, editor.attachedSheet == nil else { return }
        let visibleSize = (editor.screen ?? NSScreen.main)?.visibleFrame.size
            ?? NSSize(width: 480, height: 520)
        let size = NSSize(width: min(480, max(1, visibleSize.width - 24)),
                          height: min(460, max(1, visibleSize.height - 100)))
        let sheet = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.title = "Sistema de cifras"
        sheet.titleVisibility = .hidden
        sheet.appearance = editor.effectiveAppearance

        let content = VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                TeleprompterChordInstructions()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            TeleprompterChordHelpClose { [weak self] in self?.dismiss() }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(JarasTheme.panel)
        .foregroundStyle(JarasTheme.text)

        let host = WorkspaceEditorHostingView(rootView: content)
        if #available(macOS 13, *) { host.sizingOptions = [] }
        if #available(macOS 13.3, *) { host.safeAreaRegions = [] }
        sheet.contentView = host
        sheet.setContentSize(size)

        panel = sheet
        editor.beginSheet(sheet) { [weak self, weak sheet] _ in
            guard let sheet else { return }
            sheet.orderOut(nil)
            ProjectionWindow.dismissWorkspaceConfirmation(sheet)
            if self?.panel === sheet { self?.panel = nil }
        }
        ProjectionWindow.presentWorkspaceConfirmation(sheet)
    }

    func dismiss() {
        guard let sheet = panel else { return }
        if let parent = sheet.sheetParent {
            parent.endSheet(sheet)
        } else {
            sheet.orderOut(nil)
            ProjectionWindow.dismissWorkspaceConfirmation(sheet)
            panel = nil
        }
    }
}

private struct MacTeleprompterChordHelpAnchor: NSViewRepresentable {
    let help: MacTeleprompterChordHelp

    func makeCoordinator() -> MacTeleprompterChordHelp { help }

    func makeNSView(context: Context) -> NSView {
        let anchor = NSView(frame: .zero)
        context.coordinator.anchor = anchor
        return anchor
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func dismantleNSView(_ view: NSView, coordinator: MacTeleprompterChordHelp) {
        coordinator.dismiss()
        coordinator.anchor = nil
    }
}

struct TextItemNotepad: NSViewRepresentable {
    @Binding var text: String
    let apply: () -> Void
    let cancel: () -> Void
    var outlineStanzas = false
    var saveNote: ((String) -> Void)? = nil
    var fontSize = TextItemEditor.editingFontSize
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false; scroll.hasHorizontalScroller = false
        let editor = TextItemNotepadView()
        editor.isRichText = true; editor.importsGraphics = false; editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.editingFont = .jarasSystemFont(ofSize: fontSize)
        editor.font = editor.editingFont
        editor.usesAdaptiveColorMappingForDarkAppearance = false
        editor.textColor = .white
        editor.insertionPointColor = NSColor(JarasTheme.green)
        editor.backgroundColor = NSColor(JarasTheme.background)
        editor.textContainerInset = NSSize(width: 10, height: 10)
        editor.isVerticallyResizable = true; editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.minSize = NSSize(width: 0, height: 180)
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.outlineStanzas = outlineStanzas
        editor.loadColoredText(text); editor.delegate = context.coordinator
        editor.apply = apply; editor.cancel = cancel
        scroll.documentView = editor
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let editor = scroll.documentView as? TextItemNotepadView else { return }
        let coordinator = context.coordinator
        editor.apply = apply; editor.cancel = cancel
        editor.outlineStanzas = outlineStanzas
        if saveNote != nil {
            if !coordinator.hasUnsavedNoteChanges, coordinator.lastNoteText != text {
                editor.loadColoredText(text)
                coordinator.lastNoteText = text
            }
        } else if ItemTextColors.runs(editor.encodedText) != ItemTextColors.runs(text) {
            editor.loadColoredText(text)
        }
    }
    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        guard let editor = scroll.documentView as? TextItemNotepadView else { return }
        coordinator.finishNoteEdit(in: editor)
        if let window = editor.window, window.firstResponder === editor { window.makeFirstResponder(nil) }
        editor.delegate = nil
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: TextItemNotepad
        var lastNoteText: String
        private var noteAutosave: Task<Void, Never>?
        var hasUnsavedNoteChanges: Bool { noteAutosave != nil }

        init(_ parent: TextItemNotepad) {
            self.parent = parent
            lastNoteText = parent.text
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? TextItemNotepadView else { return }
            guard parent.saveNote != nil else {
                parent.text = editor.encodedText
                return
            }
            noteAutosave?.cancel()
            noteAutosave = Task { @MainActor [weak self, weak editor] in
                do { try await Task.sleep(nanoseconds: 350_000_000) }
                catch { return }
                guard let self, let editor else { return }
                self.noteAutosave = nil
                let text = editor.encodedText
                self.lastNoteText = text
                self.parent.saveNote?(text)
            }
        }

        fileprivate func finishNoteEdit(in editor: TextItemNotepadView) {
            guard let noteAutosave, let save = parent.saveNote else { return }
            noteAutosave.cancel()
            self.noteAutosave = nil
            let text = editor.encodedText
            // Dismantling can happen during a SwiftUI update. Publish after it returns.
            DispatchQueue.main.async { save(text) }
        }
    }
}

private final class TextItemNotepadView: NSTextView {
    var editingFont = NSFont.jarasSystemFont(ofSize: TextItemEditor.editingFontSize)
    var apply: () -> Void = {}
    var cancel: () -> Void = {}
    var outlineStanzas = false
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard outlineStanzas, let layoutManager, let textContainer else { return }
        layoutManager.ensureLayout(for: textContainer)
        NSColor(JarasTheme.secondary.opacity(0.4)).setStroke()
        for range in FullLyrics.stanzaRanges(string) {
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var box = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            box.origin.y += textContainerOrigin.y
            box.origin.x = 4
            box.size.width = bounds.width - 8
            box = box.insetBy(dx: 0, dy: -2)
            if rect.intersects(box) { NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).stroke() }
        }
    }
    override func didChangeText() {
        super.didChangeText()
        if outlineStanzas { needsDisplay = true }
    }
    private static let colorKey = NSAttributedString.Key("CatLiveItemColor")
    private var paletteWindow: NSPanel?
    var encodedText: String {
        guard let storage = textStorage else { return string }
        var runs: [ItemTextColors.Run] = []
        storage.enumerateAttribute(Self.colorKey, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            runs.append(.init(text: (storage.string as NSString).substring(with: range), color: (value as? NSNumber)?.uint32Value))
        }
        return ItemTextColors.encode(runs)
    }
    func loadColoredText(_ value: String) {
        let result = NSMutableAttributedString(string: "")
        for run in ItemTextColors.runs(value) {
            var attributes: [NSAttributedString.Key: Any] = [.font: editingFont, .foregroundColor: NSColor.white]
            if let color = run.color { attributes[.foregroundColor] = NSColor(Color(hex: color)); attributes[Self.colorKey] = NSNumber(value: color) }
            result.append(NSAttributedString(string: run.text, attributes: attributes))
        }
        textStorage?.setAttributedString(result)
        typingAttributes = [.font: editingFont, .foregroundColor: NSColor.white]
    }
    func applyTextColor(_ color: UInt32, range: NSRange) {
        guard range.length > 0, NSMaxRange(range) <= (string as NSString).length,
              shouldChangeText(in: range, replacementString: nil) else { return }
        textStorage?.addAttributes([.foregroundColor: NSColor(Color(hex: color)), Self.colorKey: NSNumber(value: color)], range: range)
        didChangeText()
    }
    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        // Coloring a selection is not a persistent typing mode. AppKit inherits
        // adjacent run attributes when the caret moves, so reset at insertion.
        let plain = (insertString as? NSAttributedString)?.string ?? (insertString as? String)
        guard let plain else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: editingFont, .foregroundColor: NSColor.white]
        typingAttributes = attributes
        super.insertText(NSAttributedString(string: plain, attributes: attributes), replacementRange: replacementRange)
    }
    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let plain = pasteboard.string(forType: .string) ??
            (pasteboard.readObjects(forClasses: [NSAttributedString.self], options: nil)?.first as? NSAttributedString)?.string
        guard let plain else { return false }
        insertText(plain, replacementRange: selectedRange())
        return true
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let selected = selectedRange()
        guard selected.length > 0, let parent = window, paletteWindow == nil else { return super.menu(for: event) }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = NSLocalizedString("Text color", comment: "")
        let dismiss: () -> Void = { [weak self, weak parent, weak panel] in
            guard let panel else { return }; parent?.endSheet(panel); panel.orderOut(nil); self?.paletteWindow = nil
        }
        panel.contentView = NSHostingView(rootView: ItemTextColorPalette(pick: { [weak self] color in
            guard let self, NSMaxRange(selected) <= (self.string as NSString).length else { dismiss(); return }
            self.applyTextColor(color, range: selected)
            dismiss(); parent.makeFirstResponder(self); self.setSelectedRange(selected)
        }, cancel: dismiss))
        paletteWindow = panel
        parent.beginSheet(panel)
        return nil
    }
    private var initiallyFocused = false
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, !initiallyFocused else { return }
        initiallyFocused = true
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window else { return }
            window.makeFirstResponder(self)
            self.setSelectedRange(NSRange(location: (self.string as NSString).length, length: 0))
        }
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancel(); return }
        if (event.keyCode == 36 || event.keyCode == 76), event.modifierFlags.contains(.command) { apply(); return }
        super.keyDown(with: event)
    }
}
#endif

struct ItemNameEditor: View {
    let apply: (String) -> Bool
    let close: () -> Void
    @State private var name: String
    @FocusState private var focused: Bool
    init(name: String, apply: @escaping (String) -> Bool, close: @escaping () -> Void) {
        self.apply = apply; self.close = close; _name = State(initialValue: name)
    }
    private func confirm() { if apply(name) { close() } }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Editar nome").font(.jarasHeadline)
            TextField("Nome do item", text: $name).focused($focused).onSubmit(confirm)
            HStack {
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save", action: confirm).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.buttonStyle(.bordered)
        }.padding(24).frame(width: 380).background(JarasTheme.panel).foregroundStyle(JarasTheme.text)
            .onAppear { focused = true }
    }
}

import UniformTypeIdentifiers
struct MIDIItemDocument: FileDocument {
    static var readableContentTypes: [UTType] { [UTType(filenameExtension: "mid") ?? .data] }
    let data: Data
    init(clip: AudioClip) throws { data = try MIDIItemExport.data(for: clip) }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

/// A MIDI item engraved as a printable score.
struct SheetMusicDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.pdf] }
    let data: Data
    init(clip: AudioClip, song: Song?) throws {
        guard let midi = clip.midi else { throw ProjectError.invalid("Expected a MIDI item") }
        let quarters = midi.sourceBPM / 60, transpose = Int((clip.pitchSemitones ?? 0).rounded())
        let notes: [[String: NSNumber]] = clip.midiDisplayNotes().map { note in
            ["start": NSNumber(value: max(0, (note.start - clip.startTime) * quarters)),
             "length": NSNumber(value: max(0, (note.end - note.start) * quarters)),
             "pitch": NSNumber(value: min(127, max(0, note.pitch + transpose)))]
        }
        guard !notes.isEmpty else { throw ProjectError.invalid(JarasLocalization.string("This MIDI item has no notes")) }
        guard let pdf = JarasSheetMusic.pdf(withNotes: notes, title: clip.name, tempo: midi.sourceBPM,
                                            numerator: Int32(song?.meterBeats ?? 4), denominator: Int32(song?.meterUnit ?? 4))
        else { throw ProjectError.invalid(JarasLocalization.string("Could not create the sheet music")) }
        data = pdf
    }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct ItemTextColorPalette: View {
    let pick: (UInt32) -> Void
    let cancel: () -> Void
    var body: some View {
        VStack(spacing: 18) {
            Text("Text color").font(.jarasHeadline)
            HStack(spacing: 10) {
                ForEach(ItemTextColors.palette, id: \.self) { color in
                    Button { pick(color) } label: {
                        RoundedRectangle(cornerRadius: 6).fill(Color(hex: color)).frame(width: 30, height: 36)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.4)))
                    }.buttonStyle(.plain).accessibilityLabel(String(format: "#%06X", color))
                }
            }
            Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
        }.padding(20).background(JarasTheme.panel).foregroundStyle(JarasTheme.text)
    }
}
extension ItemTextColors {
    static func view(_ value: String, display: (String) -> String = { $0 }, fallback: Color? = nil) -> Text {
        runs(value).reduce(Text("")) { result, run in
            let part = Text(verbatim: display(run.text))
            return result + ((run.color.map { Color(hex: $0) } ?? fallback).map { part.foregroundColor($0) } ?? part)
        }
    }
    #if os(macOS)
    static func attributed(_ value: String, font: NSFont, fallback: NSColor) -> NSAttributedString {
        let text = NSMutableAttributedString(string: "")
        for run in runs(value) { text.append(NSAttributedString(string: run.text, attributes: [.font: font, .foregroundColor: run.color.map { NSColor(Color(hex: $0)) } ?? fallback])) }
        return text
    }
    #endif
}
