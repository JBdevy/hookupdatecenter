import SwiftUI
import UniformTypeIdentifiers
import Combine

/// An action delivered through the SwiftUI environment. SwiftUI cannot compare
/// closures, so a closure value counted as changed on every parent update and
/// re-rendered every reader: all mixer rows, footer strips and timeline rows
/// re-rendered whenever a menu, modal or tool window opened. Equality uses the
/// owner's identity instead. The owner keeps the handler current.
struct EnvironmentAction<Input>: Equatable {
    let id: AnyHashable
    fileprivate let run: (Input) -> Void
    init(id: AnyHashable, _ run: @escaping (Input) -> Void) { self.id = id; self.run = run }
    func callAsFunction(_ input: Input) { run(input) }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    static var none: Self { Self(id: "none") { _ in } }
}
typealias OpenFXAction = EnvironmentAction<(UUID?, String)>
extension EnvironmentAction where Input == (UUID?, String) {
    init(id: AnyHashable, _ run: @escaping (UUID?, String) -> Void) { self.id = id; self.run = { run($0.0, $0.1) } }
    func callAsFunction(_ track: UUID?, _ effect: String) { run((track, effect)) }
}

private struct OpenFXKey: EnvironmentKey { static let defaultValue = OpenFXAction.none }
private struct OpenClipFXChainKey: EnvironmentKey { static let defaultValue = EnvironmentAction<UUID>.none }
extension EnvironmentValues {
    var openFX: OpenFXAction { get { self[OpenFXKey.self] } set { self[OpenFXKey.self] = newValue } }
    var openClipFXChain: EnvironmentAction<UUID> { get { self[OpenClipFXChainKey.self] } set { self[OpenClipFXChainKey.self] = newValue } }
}
enum FXModelLookup {
    static func clip(_ id: UUID, in project: Project) -> AudioClip? {
        for song in project.songs { for track in song.tracks { if let clip = track.clips.first(where: { $0.id == id }) { return clip } } }
        return nil
    }
    static func track(_ id: UUID, in project: Project) -> Track? {
        for song in project.songs { if let track = song.tracks.first(where: { $0.id == id }) { return track } }
        return nil
    }
}
/// Addresses an existing effect by its track and slot key. The plug-in
/// identity is used only to find siblings, never to select a specific slot.
struct PluginTrackTarget: Hashable {
    let track: UUID?
    let effect: String
}

enum PluginTrackMenuEntries {
    struct Entry: Identifiable {
        let id: PluginTrackTarget
        let title: String
    }

    static func matching(_ target: PluginTrackTarget, in project: Project,
                         chain: NativeFXSettings) -> [Entry] {
        guard chain.effectKeys.contains(target.effect) else { return [] }
        let identity = FXPreset.identity(chain, effect: target.effect)
        var entries = [Entry]()
        for song in project.songs {
            for track in song.tracks where track.kind == .standard {
                guard let effects = track.fx else { continue }
                entries += entriesOnTrack(track.id, name: track.name, chain: effects, identity: identity)
            }
        }
        if let master = project.masterFX {
            entries += entriesOnTrack(nil, name: JarasLocalization.string("Main"),
                                      chain: master, identity: identity)
        }
        return entries
    }

    static func entriesOnTrack(_ track: UUID?, name: String, chain: NativeFXSettings,
                               identity: String) -> [Entry] {
        let effects = chain.effectKeys.filter { FXPreset.identity(chain, effect: $0) == identity }
        return effects.enumerated().map { index, effect in
            Entry(id: PluginTrackTarget(track: track, effect: effect),
                  title: effects.count > 1 ? "\(name) - \(index + 1)" : name)
        }
    }
}

#if os(iOS)
private struct IpadPluginTrackMenu: View, Equatable {
    let show: ShowController
    let target: PluginTrackTarget
    let projectRevision: UInt64
    let select: (PluginTrackTarget) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.show === rhs.show && lhs.target == rhs.target && lhs.projectRevision == rhs.projectRevision
    }

    var body: some View {
        let entries = PluginTrackMenuEntries.matching(target, in: show.snapshot.project,
                                                      chain: show.fxSettings(target.track))
        if let current = entries.first(where: { $0.id == target }) {
            Menu {
                ForEach(entries) { entry in
                    Button {
                        if entry.id != target { select(entry.id) }
                    } label: {
                        if entry.id == target { Label(entry.title, systemImage: "checkmark") }
                        else { Text(verbatim: entry.title) }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(verbatim: current.title).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption2)
                }
                .font(.jarasCaption)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Track")
            .accessibilityValue(Text(verbatim: current.title))
            .accessibilityIdentifier("plugin-track-selector")
        }
    }
}
#endif

struct FXEditor: View {
    let show: ShowController
    let track: UUID?
    let clip: UUID?
    let clipChainEditor: Bool
    let close: () -> Void
    @State private var settings: NativeFXSettings
    let page: String
    let effectKey: String
    private let project: UUID
    private let fallbackSettings: NativeFXSettings
    private let waveItemDuration: Double?
    @State private var selected: UUID?
    @State private var eqMeter = TrackMeterLevel()
    @State private var eqGesture = EQEditorGesture()
    @State private var changed = false
    @State private var choosingSample = false
    @State private var sampleBusy = false
    @State private var sampleError = ""
    @State private var choosingImpulse = false
    @State private var impulseBusy = false
    @State private var impulseError = ""
    #if os(iOS)
    var selectPluginTrack: ((PluginTrackTarget) -> Void)? = nil
    @State private var presetLibrary = FXPresetLibrary()
    @State private var selectedPresetID: String?
    @State private var showingPresetName = false
    @State private var presetName = ""
    @State private var presetError: String?
    @State private var historyCanUndo = false
    @State private var historyCanRedo = false
    #endif
    init(show: ShowController, track: UUID?, clip: UUID? = nil, clipChainEditor: Bool = false, effect: String, close: @escaping () -> Void) {
        self.show = show; self.track = track; self.clip = clip; self.clipChainEditor = clipChainEditor; self.close = close; effectKey = effect; project = show.snapshot.project.id
        let chain = clip.map { show.clipFXSettings($0) } ?? show.fxSettings(track)
        page = chain.kind(of: effect)
        waveItemDuration = effect == NativeFXSettings.waveLFOName ? clip.flatMap { FXModelLookup.clip($0, in: show.snapshot.project)?.duration } : nil
        let initial = chain.settings(for: effect)
        fallbackSettings = initial
        _settings = State(initialValue: initial); _selected = State(initialValue: initial.bands.first?.id)
    }
    private var title: String {
        if let clip { return FXModelLookup.clip(clip, in: show.snapshot.project)?.name ?? "—" }
        return track.flatMap { id in FXModelLookup.track(id, in: show.snapshot.project)?.name } ?? "Main"
    }
    private var trackCaption: some View {
        Text(verbatim: title).font(.jarasCaption).foregroundStyle(Color.white.opacity(0.70)).lineLimit(1)
    }
    private var editorBackground: LinearGradient {
        LinearGradient(colors: NativeFXAppearance.chassis,
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
    private var currentSettings: NativeFXSettings {
        if let clip { return (FXModelLookup.clip(clip, in: show.snapshot.project)?.fx ?? fallbackSettings).settings(for: effectKey) }
        return show.fxSettings(track).settings(for: effectKey)
    }
    private let enabledTitle = "Enabled"
    private var drumAudio: StemAudioPlayback {
        #if os(macOS)
        DesktopProjectTabs.shared.audio(for: show)
        #else
        StemAudioPlayback.shared
        #endif
    }
    private var audioTarget: UUID? { clip ?? track }
    private var compactControls: Bool { page == "Delay" || page == "Reverb" || page == NativeFXSettings.reverbConvolution || NativeCreativeEffect(rawValue: page) != nil }
    private func remove() {
        if let clip { show.removeClipFX(clip, effect: effectKey) }
        else { show.removeFX(track, effect: effectKey) }
        close()
    }
    private func applyEditorSettings(_ value: NativeFXSettings) {
        guard show.snapshot.project.id == project else { return }
        let current = currentSettings
        guard current.merging(effect: page, from: value) != current else { return }
        changed = true
        #if os(iOS)
        selectedPresetID = nil
        #endif
        if let clip { show.updateClipFX(clip, effect: effectKey, settings: value) }
        else { show.updateFX(track, effect: effectKey, settings: value) }
    }

    private func beginEQGesture(_ band: UUID, onGraph: Bool = false) {
        guard let original = settings.bands.first(where: { $0.id == band }) else { return }
        selected = band
        eqGesture.begin(band: original, onGraph: onGraph, session: show.projectSessionID)
    }

    private func previewEQGesture() {
        guard eqGesture.session == show.projectSessionID, eqGesture.shouldPreview() else { return }
        show.previewEQEditorGesture(track, clip: clip, effect: effectKey, settings: settings)
    }

    private func endEQGesture() {
        guard let session = eqGesture.session else { return }
        eqGesture.end()
        guard session == show.projectSessionID else { return }
        let current = currentSettings
        if current.merging(effect: page, from: settings) == current {
            show.previewEQEditorGesture(track, clip: clip, effect: effectKey, settings: settings)
        } else {
            applyEditorSettings(settings)
        }
        show.commitFX()
    }

    var body: some View {
        VStack(spacing: 16) {
            if !clipChainEditor {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        #if os(iOS)
                        if selectPluginTrack == nil { trackCaption }
                        #else
                        trackCaption
                        #endif
                        Text(verbatim: EffectPresentation.title(page)).font(.jarasSystem(size: 23, weight: .semibold))
                    }
                    Spacer()
                    Button("Remove effect", action: remove).controlSize(.small)
                    Button(action: close) { Image(systemName: "xmark").frame(width: 32, height: 32).contentShape(Rectangle()) }
                        .buttonStyle(.plain).jarasHelp("Close")
                }
            }
            #if os(iOS)
            ipadFXToolbar
            #endif
            switch page {
            case "CatSynth":
                CatSynthEditor(bank: Binding(get: { settings.catSynth ?? CatSynthBank() }, set: { settings.catSynth = $0 }),
                               enabled: Binding(get: { settings.catSynthEnabled == true }, set: { settings.catSynthEnabled = $0 }),
                               audio: drumAudio, track: audioTarget, effect: effectKey)
            case "Drummer Pad 16", "Drummer Pad 48":
                if let kind = DrummerPadKind(rawValue: page) {
                    DrummerPadEditor(kind: kind, kit: Binding(get: { settings.drumKit(kind) }, set: { settings.setDrumKit($0, for: kind) }), audio: drumAudio, track: audioTarget, effect: effectKey)
                }
            case "Instruments": InstrumentParameterEditor(name: InstrumentLibrary.displayName(settings.instrumentID), category: InstrumentLibrary.category(settings.instrumentID), parameters: Binding(get: { settings.instrumentParameters ?? InstrumentLibrary.parameters(settings.instrumentID) }, set: { settings.instrumentParameters = $0 }))
            case "CatLive Trigger": triggerEditor
            case "Cat Gate": gateEditor
            case "EQ": equalizer
            case "Compressor":
                HStack {
                    Toggle(enabledTitle, isOn: $settings.compressorEnabled).toggleStyle(.switch).tint(JarasTheme.green).mapFXMIDI(.enabled, name: "Enabled", range: 0...1)
                    Spacer()
                    channelControls("Compressor")
                }
                HStack(spacing: 30) {
                    DynamicsThresholdMeter(track: audioTarget, effect: effectKey, threshold: $settings.threshold, compressor: true)
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 2), spacing: 22) {
                        FXKnob("Ratio", value: $settings.ratio, range: 1...20, unit: ":1", reset: 4, parameter: .ratio)
                        FXKnob("Gain", value: $settings.makeup, range: -12...24, unit: "dB", reset: 0, parameter: .makeup)
                        FXKnob("Attack", value: $settings.attack, range: 0.0001...0.2, unit: "ms", multiplier: 1000, logarithmic: true, reset: 0.005, parameter: .attack)
                        FXKnob("Release", value: $settings.release, range: 0.01...3, unit: "ms", multiplier: 1000, logarithmic: true, reset: 0.1, parameter: .release)
                    }
                }.padding(18).nativeFXRack()
            case "Limiter":
                Toggle(enabledTitle, isOn: Binding(get: { settings.limiterEnabled == true }, set: { settings.limiterEnabled = $0 })).toggleStyle(.switch).tint(JarasTheme.green).mapFXMIDI(.enabled, name: "Enabled", range: 0...1)
                HStack(spacing: 26) {
                    EffectVerticalMeters(track: audioTarget, effect: effectKey)
                    FXKnob("Gain", value: $settings.limiterParameters.inputGain, range: -24...24, unit: "dB", reset: 0, parameter: .limiterGain)
                    FXKnob("Ceiling", value: $settings.limiterParameters.ceiling, range: -24...0, unit: "dB", reset: -0.1, parameter: .limiterCeiling)
                    FXKnob("Release", value: $settings.limiterParameters.release, range: 0.01...3, unit: "ms", multiplier: 1000, logarithmic: true, reset: 0.1, parameter: .limiterRelease)
                }.padding(18).nativeFXRack()
            case "Pitch":
                Toggle(enabledTitle, isOn: Binding(get: { settings.pitchEnabled == true }, set: { settings.pitchEnabled = $0 })).toggleStyle(.switch).tint(JarasTheme.green).mapFXMIDI(.enabled, name: "Enabled", range: 0...1)
                HStack(spacing: 24) {
                    FXKnob("Semitones", value: Binding(get: { settings.semitones }, set: { settings.pitchSemitones = $0.rounded() }),
                           range: -12...12, unit: "st", reset: 0, parameter: .pitchSemitones)
                    FXKnob("Formant", value: Binding(get: { settings.formantSemitones }, set: { settings.pitchFormant = ($0 * 10).rounded() / 10 }),
                           range: -12...12, unit: "st", reset: 0, parameter: .pitchFormant)
                }.padding(24).nativeFXRack()
            case "Delay":
                HStack {
                    Toggle(enabledTitle, isOn: $settings.delayEnabled).toggleStyle(.switch).tint(JarasTheme.green).mapFXMIDI(.enabled, name: "Enabled", range: 0...1)
                    Spacer()
                    channelControls("Delay")
                }
                HStack(spacing: 26) {
                    EffectVerticalMeters(track: audioTarget, effect: effectKey)
                    FXKnob("Time", value: $settings.delayTime, range: 0.01...2, unit: "ms", multiplier: 1000, logarithmic: true, reset: 0.25, parameter: .delayTime)
                    FXKnob("Feedback", value: $settings.feedback, range: 0...90, unit: "%", reset: 25, parameter: .feedback)
                    FXKnob("Mix", value: $settings.delayMix, range: 0...100, unit: "%", reset: 20, parameter: .delayMix)
                }.padding(18).nativeFXRack()
            case "Arpeggiator":
                Toggle(enabledTitle, isOn: Binding(get: { settings.arpeggiatorEnabled == true },
                                                set: { settings.arpeggiatorEnabled = $0 }))
                    .toggleStyle(.switch).tint(JarasTheme.green)
                ArpeggiatorControls(parameters: Binding(
                    get: { settings.arpeggiator ?? NativeArpeggiatorSettings() },
                    set: { settings.arpeggiator = $0 }))
            case "Chorus", "Phaser", "Amp", "Gate Divisor", "Soft Clipper":
                if let effect = NativeCreativeEffect(rawValue: page) { creativeEditor(effect) }
            case "EQ - 31 Band":
                graphicEQEditor
            case NativeFXSettings.waveLFOName:
                VStack {
                    Toggle(enabledTitle, isOn: Binding(get: { settings.waveLFOEnabled == true }, set: { settings.waveLFOEnabled = $0 }))
                    let wave = settings.waveLFOParameters
                    ADSREnvelopeGraph(wave: wave, color: settings.waveLFOEnabled == true ? JarasTheme.green : .gray, duration: waveItemDuration)
                        .padding(8).frame(maxWidth: .infinity).frame(height: 74)
                        .background(Color(hex: 0x161020), in: RoundedRectangle(cornerRadius: 7))
                    HStack {
                        FXKnob("Attack", value: $settings.waveLFOParameters.attack, range: 0...60, unit: "s", logarithmic: true, reset: 0.05)
                        FXKnob("Hold", value: $settings.waveLFOParameters.hold, range: 0...60, unit: "s", logarithmic: true, reset: 0)
                        FXKnob("Decay", value: $settings.waveLFOParameters.decay, range: 0...60, unit: "s", logarithmic: true, reset: 0.20)
                        FXKnob("Sustain", value: Binding(get: { settings.waveLFOParameters.sustain * 100 }, set: { settings.waveLFOParameters.sustain = $0 / 100 }), range: 0...100, unit: "%", reset: 75)
                        FXKnob("Release", value: $settings.waveLFOParameters.release, range: 0...60, unit: "s", logarithmic: true, reset: 0.25)
                    }
                }
            case NativeFXSettings.reverbConvolution:
                convolutionEditor
            default:
                HStack {
                    Toggle(enabledTitle, isOn: $settings.reverbEnabled).toggleStyle(.switch).tint(JarasTheme.green).mapFXMIDI(.enabled, name: "Enabled", range: 0...1)
                    Picker(String("Space"), selection: $settings.reverbRoom) {
                        Text(verbatim: "Room").tag(0); Text(verbatim: "Hall").tag(1); Text(verbatim: "Plate").tag(2)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 280).mapFXMIDI(.reverbRoom, name: "Space", range: 0...2)
                    Spacer()
                    channelControls("Reverb")
                }
                HStack(spacing: 14) {
                    EffectVerticalMeters(track: audioTarget, effect: effectKey)
                    FXKnob("Mix", value: $settings.reverbMix, range: 0...100, unit: "%", reset: 20, parameter: .reverbMix)
                    FXKnob("Decay", value: $settings.reverbDecay, range: 0.1...20, unit: "s", logarithmic: true, reset: 2, parameter: .reverbDecay)
                    FXKnob("Low Cut", value: $settings.reverbLowCut, range: 20...2000, unit: "Hz", logarithmic: true, reset: 80, parameter: .reverbLowCut)
                    FXKnob("High Cut", value: $settings.reverbHighCut, range: 2000...20000, unit: "Hz", logarithmic: true, reset: 12000, parameter: .reverbHighCut)
                }.padding(18).nativeFXRack()

            }
        }.fileImporter(isPresented: $choosingSample, allowedContentTypes: ["wav","mp3"].compactMap { UTType(filenameExtension: $0) }) { result in
            switch result {
            case .success(let url): importSample(url)
            case .failure(let error): sampleError = error.localizedDescription
            }
        }.environment(\.fxDialAccent, NativeFXAppearance.accent(page))
        .environment(\.fxMIDIScope, FXMIDIScope(track: track, clip: clip, effect: effectKey))
        #if os(iOS)
        .padding(12).frame(maxWidth: .infinity, minHeight: compactControls ? 260 : 410)
        .background { editorBackground }.foregroundStyle(JarasTheme.text)
        #else
        .padding(clipChainEditor ? 0 : 20).frame(minWidth: page == NativeFXSettings.waveLFOName ? 500 : clipChainEditor ? 600 : 640, idealWidth: page == NativeFXSettings.waveLFOName ? 520 : clipChainEditor ? 700 : 740, maxWidth: .infinity, minHeight: page == NativeFXSettings.waveLFOName ? 330 : compactControls ? (clipChainEditor ? 260 : 340) : (clipChainEditor ? 410 : 540), idealHeight: page == NativeFXSettings.waveLFOName ? 350 : compactControls ? (clipChainEditor ? 280 : 360) : (clipChainEditor ? 440 : 560), maxHeight: .infinity).background { editorBackground }.foregroundStyle(JarasTheme.text).clipShape(RoundedRectangle(cornerRadius: 12)).shadow(radius: clipChainEditor ? 0 : 20)
        #endif
            .onChange(of: settings) { value in
                guard eqGesture.session == nil else { return }
                applyEditorSettings(value)
            }
            .onReceive(show.$snapshot.map { snapshot in
                if let clip { return FXModelLookup.clip(clip, in: snapshot.project)?.fx ?? fallbackSettings }
                return track.flatMap { id in FXModelLookup.track(id, in: snapshot.project)?.fx } ?? (track == nil ? snapshot.project.masterFX : nil) ?? NativeFXSettings()
            }.removeDuplicates()) { current in
                guard eqGesture.session == nil else { return }
                settings = settings.merging(effect: page, from: current.settings(for: effectKey))
            }
            .onAppear { drumAudio.observeEffect(audioTarget, effect: effectKey, active: true) }
            .onDisappear {
                endEQGesture()
                drumAudio.observeEffect(audioTarget, effect: effectKey, active: false)
                if changed && show.snapshot.project.id == project { show.commitFX() }
            }
            #if os(macOS)
            .onExitCommand(perform: close)
            #else
            .onAppear { reloadPresets() }
            .onReceive(show.$canUndo) { historyCanUndo = $0 }
            .onReceive(show.$canRedo) { historyCanRedo = $0 }
            .onReceive(NotificationCenter.default.publisher(for: FXPresetStore.didChange)) { notice in
                if notice.object as? URL == FXPresetStore.shared.url { reloadPresets() }
            }
            .alert("Save preset", isPresented: $showingPresetName) {
                TextField("Preset name", text: $presetName)
                Button("Cancel", role: .cancel) {}
                Button("Save") { savePreset() }
                    .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .alert("Presets", isPresented: Binding(
                get: { presetError != nil },
                set: { if !$0 { presetError = nil } }
            )) {
                Button("OK") { presetError = nil }
            } message: {
                Text(verbatim: presetError ?? "")
            }
            #endif
    }

    #if os(iOS)
    func pluginTrackSelection(_ select: @escaping (PluginTrackTarget) -> Void) -> Self {
        var editor = self
        editor.selectPluginTrack = select
        return editor
    }

    static func ipadPreferredSize(for effect: String) -> CGSize {
        switch effect {
        case "CatSynth": return CGSize(width: 980, height: 640)
        case "Drummer Pad 48", "EQ - 31 Band": return CGSize(width: 900, height: 470)
        case "Drummer Pad 16": return CGSize(width: 750, height: 520)
        case NativeFXSettings.waveLFOName: return CGSize(width: 540, height: 440)
        case "Delay", "Reverb", NativeFXSettings.reverbConvolution:
            return CGSize(width: 610, height: 370)
        default: return CGSize(width: 700, height: 475)
        }
    }

    private var presetChain: NativeFXSettings {
        if let clip { return show.clipFXSettings(clip) }
        return show.fxSettings(track)
    }

    private var ipadFXToolbar: some View {
        let chain = presetChain
        let identity = FXPreset.identity(chain, effect: effectKey)
        let presets = presetLibrary.entries(for: identity)
        let chosen = presets.first { $0.id == selectedPresetID }
        let defaultID = presetLibrary.defaults[identity] ?? ""
        let canUsePresets = chain.inserted.contains(effectKey) && DrummerPadKind(rawValue: page) == nil
        return HStack(spacing: 6) {
            if clip == nil, let selectPluginTrack {
                IpadPluginTrackMenu(show: show, target: .init(track: track, effect: effectKey),
                                    projectRevision: show.projectRevision, select: selectPluginTrack)
                    .equatable()
                    .frame(maxWidth: 160, alignment: .leading)
            }
            Button { restoreFXHistory(redo: false) } label: {
                Image(systemName: "arrow.uturn.backward")
            }.accessibilityLabel("Undo").disabled(!(historyCanUndo || changed))
            Button { restoreFXHistory(redo: true) } label: {
                Image(systemName: "arrow.uturn.forward")
            }.accessibilityLabel("Redo").disabled(!historyCanRedo || changed)
            if canUsePresets {
                Menu {
                    Button { applyPreset(id: "") } label: {
                        presetMenuLabel(JarasLocalization.string("Default"), id: "", defaultID: defaultID)
                    }
                    ForEach(presets) { preset in
                        Button { applyPreset(id: preset.id) } label: {
                            presetMenuLabel(preset.name, id: preset.id, defaultID: defaultID)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(verbatim: chosen?.name ?? JarasLocalization.string(selectedPresetID == "" ? "Default" : "Personalizado"))
                            .lineLimit(1).truncationMode(.tail)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                }.accessibilityLabel("Presets").layoutPriority(1)
                Button("Save preset…") { presetName = ""; showingPresetName = true }
                Button("Use as default") { setDefaultPreset() }
                    .disabled(selectedPresetID == nil || selectedPresetID == defaultID)
            }
            Spacer(minLength: 0)
        }.buttonStyle(IpadDialogButtonStyle())
    }

    private func presetMenuLabel(_ title: String, id: String, defaultID: String) -> some View {
        Label {
            Text(verbatim: id == defaultID ? title + " ★" : title)
        } icon: {
            if selectedPresetID == id { Image(systemName: "checkmark") }
        }
    }

    private func factoryPreset(for chain: NativeFXSettings) throws -> FXPreset {
        let instrument = chain.settings(for: effectKey).instrumentID
        var factory = NativeFXSettings()
        let key = factory.appendNative(page, instrument: instrument,
            parameters: page == "Instruments" ? InstrumentLibrary.parameters(instrument) : nil)
        return try FXPreset(name: "Factory", settings: factory, effect: key)
    }

    private func reloadPresets() {
        do {
            presetLibrary = try FXPresetStore.shared.read()
            updatePresetSelection()
        } catch { presetError = error.localizedDescription }
    }

    private func updatePresetSelection() {
        let chain = presetChain
        let identity = FXPreset.identity(chain, effect: effectKey)
        let match = presetLibrary.entries(for: identity).first { $0.matches(chain, effect: effectKey) }
        selectedPresetID = match?.id
        if match == nil, (try? factoryPreset(for: chain).matches(chain, effect: effectKey)) == true {
            selectedPresetID = ""
        }
    }

    private func restoreFXHistory(redo: Bool) {
        guard show.snapshot.project.id == project else { return }
        show.commitFX()
        changed = false
        if redo { show.redo() } else { show.undo() }
        updatePresetSelection()
    }

    private func applyPreset(id: String) {
        guard show.snapshot.project.id == project else { return }
        do {
            let chain = presetChain
            let preset: FXPreset
            if id.isEmpty { preset = try factoryPreset(for: chain) }
            else {
                guard let saved = presetLibrary.presets.first(where: { $0.id == id }) else { return }
                preset = saved
            }
            let updated = try preset.applying(to: chain, effect: effectKey)
            show.commitFX()
            if let clip { show.previewClipFX(clip, settings: updated) }
            else { show.previewFX(track, settings: updated) }
            show.commitFX()
            changed = false
            updatePresetSelection()
        } catch { presetError = error.localizedDescription }
    }

    private func savePreset() {
        guard show.snapshot.project.id == project else { return }
        do {
            let preset = try FXPreset(name: presetName, settings: presetChain, effect: effectKey)
            var library = try FXPresetStore.shared.read()
            try library.save(preset)
            try FXPresetStore.shared.write(library)
            presetLibrary = library
            selectedPresetID = preset.id
        } catch { presetError = error.localizedDescription }
    }

    private func setDefaultPreset() {
        guard show.snapshot.project.id == project, let id = selectedPresetID else { return }
        do {
            var library = try FXPresetStore.shared.read()
            try library.setDefault(id.isEmpty ? nil : id, plugin: FXPreset.identity(presetChain, effect: effectKey))
            try FXPresetStore.shared.write(library)
            presetLibrary = library
        } catch { presetError = error.localizedDescription }
    }
    #endif

    private func channelControls(_ effect: String) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: "Channel -").font(.jarasCaption).foregroundStyle(JarasTheme.secondary)
                .fixedSize()
            ForEach(0..<2, id: \.self) { index in
                let bit = 1 << index
                Toggle(String(index + 1), isOn: Binding(
                    get: { settings.channels(for: effect) & bit != 0 },
                    set: { checked in
                        let mask = settings.channels(for: effect)
                        settings.setChannels(checked ? mask | bit : mask & ~bit, for: effect)
                    }))
                    #if os(macOS)
                    .toggleStyle(.checkbox)
                    #else
                    .toggleStyle(FXChannelCheckboxStyle())
                    #endif
                    .tint(JarasTheme.green)
                    .accessibilityLabel(Text(verbatim: "Channel \(index + 1)"))
            }
        }
    }

    #if os(iOS)
    private struct FXChannelCheckboxStyle: ToggleStyle {
        func makeBody(configuration: Configuration) -> some View {
            Button {
                configuration.isOn.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                        .foregroundStyle(configuration.isOn ? JarasTheme.green : JarasTheme.secondary)
                    configuration.label
                }.frame(minWidth: 34, minHeight: 32).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityAddTraits(configuration.isOn ? .isSelected : [])
        }
    }
    #endif

    private func creativeValue(_ effect: NativeCreativeEffect, _ parameter: NativeCreativeEffect.Parameter) -> Binding<Double> {
        Binding(get: { settings.creativeParameters(effect)?[parameter.key] ?? parameter.initial }, set: { value in
            var parameters = settings.creativeParameters(effect) ?? [:]
            parameters[parameter.key] = parameter.key == "division" || parameter.key == "steps" ? value.rounded() : value
            settings.setCreativeParameters(parameters, for: effect)
        })
    }

    private func creativeEditor(_ effect: NativeCreativeEffect) -> some View {
        let gated = effect == .divisionGate
        return VStack(spacing: 14) {
            HStack {
                Toggle(enabledTitle, isOn: Binding(get: { settings.isEnabled(effect.rawValue) },
                    set: { settings.setEnabled(effect.rawValue, enabled: $0) }))
                    .toggleStyle(.switch).tint(JarasTheme.green)
                Spacer()
                if gated { Text(verbatim: "BPM Sync").foregroundStyle(JarasTheme.secondary) }
            }
            if gated {
                let steps = creativeValue(effect, effect.parameters[3])
                HStack(spacing: 4) {
                    ForEach(0..<16, id: \.self) { step in
                        let bit = 1 << step
                        let active = Int(steps.wrappedValue) & bit != 0
                        Button {
                            steps.wrappedValue = Double(Int(steps.wrappedValue) ^ bit)
                        } label: {
                            Text(String(step + 1)).font(.jarasSystem(size: 11, weight: .semibold))
                                .frame(maxWidth: .infinity).frame(height: 28)
                                .background(active ? JarasTheme.green : JarasTheme.panel, in: RoundedRectangle(cornerRadius: 4))
                                .foregroundStyle(active ? .black : JarasTheme.text)
                        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
            }
            HStack(spacing: 14) {
                ForEach(effect.parameters.filter { $0.key != "steps" }, id: \.key) { parameter in
                    if parameter.key == "division" {
                        Picker(String("Division"), selection: creativeValue(effect, parameter)) {
                            ForEach([2, 4, 8, 12, 16, 24, 32], id: \.self) { division in
                                Text("1/\(division)").tag(Double(division))
                            }
                        }.frame(maxWidth: .infinity)
                    } else {
                        FXKnob(parameter.title, value: creativeValue(effect, parameter), range: parameter.range,
                            unit: parameter.unit, reset: parameter.initial)
                    }
                }
            }.padding(18).nativeFXRack()
        }
    }

    private var graphicEQEditor: some View {
        let effect = NativeCreativeEffect.graphicEQ
        let parameters = effect.parameters
        return VStack(spacing: 12) {
            HStack {
                Toggle(enabledTitle, isOn: Binding(get: { settings.isEnabled(effect.rawValue) },
                    set: { settings.setEnabled(effect.rawValue, enabled: $0) }))
                    .toggleStyle(.switch).tint(JarasTheme.green)
                Spacer()
                Button("Reset") { settings.setCreativeParameters(nil, for: effect) }
            }
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    Text(verbatim: "dB").frame(height: 22)
                    VStack {
                        ForEach(["+12", "+6", "0", "−6", "−12"], id: \.self) { label in
                            if label != "+12" { Spacer(minLength: 0) }
                            Text(verbatim: label)
                        }
                    }.frame(height: 146)
                    Color.clear.frame(height: 24).accessibilityHidden(true)
                }
                .font(.jarasSystem(size: 9, weight: .medium))
                .monospacedDigit().foregroundStyle(JarasTheme.secondary)
                .frame(width: 27)
                HStack(spacing: 0) {
                    ForEach(parameters.dropLast(), id: \.key) { graphicEQFader($0) }
                }
                .background(alignment: .top) {
                    VStack {
                        ForEach(0..<5) { index in
                            if index > 0 { Spacer(minLength: 0) }
                            Rectangle().fill(Color.white.opacity(index == 2 ? 0.26 : 0.08)).frame(height: 1)
                        }
                    }.frame(height: 136).padding(.top, 27).allowsHitTesting(false)
                }
                Rectangle().fill(Color.white.opacity(0.16)).frame(width: 1, height: 192)
                    .padding(.horizontal, 5).accessibilityHidden(true)
                if let output = parameters.last { graphicEQFader(output).frame(width: 38) }
            }
            .padding(.horizontal, 8).padding(.vertical, 10)
            .background {
                RoundedRectangle(cornerRadius: 9).fill(LinearGradient(
                    colors: [Color(hex: 0x241a2e), Color(hex: 0x15121c)],
                    startPoint: .top, endPoint: .bottom))
            }
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.13)).allowsHitTesting(false) }
        }
    }

    private func graphicEQFader(_ parameter: NativeCreativeEffect.Parameter) -> some View {
        GraphicEQFader(parameter: parameter, value: creativeValue(.graphicEQ, parameter))
    }

    private var triggerEditor: some View {
        VStack(spacing: 14) {
            HStack {
                Toggle(enabledTitle, isOn: Binding(get: { settings.triggerEnabled == true }, set: { settings.triggerEnabled = $0 }))
                    .toggleStyle(.switch).tint(JarasTheme.green).mapFXMIDI(.enabled, name: "Enabled", range: 0...1)
                Spacer()
                Button("Load sample…") { choosingSample = true }.disabled(sampleBusy)
                if sampleBusy { ProgressView().controlSize(.small) }
            }
            Text(settings.trigger?.samplePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? String(localized: "No sample loaded"))
                .font(.jarasSystem(size: 12, weight: .semibold)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                .padding(10).nativeFXRack()
            if !sampleError.isEmpty { Text(LocalizedStringKey(sampleError)).font(.jarasCaption).foregroundStyle(.red) }
            TriggerSampleStatus(target: audioTarget, effect: effectKey)
            Text("WAV / MP3 · Mono / Stereo · 60 s max").font(.jarasCaption).foregroundStyle(JarasTheme.secondary)
            HStack(spacing: 12) {
            EffectVerticalMeters(track: audioTarget, effect: effectKey)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 18) {
                FXKnob("Threshold", value: $settings.triggerParameters.threshold, range: -80...0, unit: "dB", reset: -30, parameter: .triggerThreshold)
                FXKnob("Retrigger", value: $settings.triggerParameters.retrigger, range: 0...2, unit: "ms", multiplier: 1000, logarithmic: true, reset: 0.08, parameter: .triggerRetrigger)
                FXKnob("Gain", value: $settings.triggerParameters.gain, range: -24...24, unit: "dB", reset: 0, parameter: .triggerGain)
                // Each replacement hit follows the level of the hit that fired it.
                Toggle("Hit Dynamics", isOn: Binding(get: { settings.triggerParameters.dynamics == true },
                                                 set: { settings.triggerParameters.dynamics = $0 ? true : nil }))
                    .toggleStyle(.switch).tint(JarasTheme.green).font(.jarasCaption)
                    .jarasHelp("The triggered sample plays at the same level as each incoming hit.")
                FXKnob("Attack", value: $settings.triggerParameters.attack, range: 0...10, unit: "ms", multiplier: 1000, logarithmic: true, reset: 0, parameter: .triggerAttack)
                FXKnob("Decay", value: $settings.triggerParameters.decay, range: 0...10, unit: "ms", multiplier: 1000, logarithmic: true, reset: 0.1, parameter: .triggerDecay)
                FXKnob("Sustain", value: $settings.triggerParameters.sustain, range: 0...1, unit: "%", multiplier: 100, reset: 1, parameter: .triggerSustain)
                FXKnob("Release", value: $settings.triggerParameters.release, range: 0...20, unit: "ms", multiplier: 1000, logarithmic: true, reset: 0.02, parameter: .triggerRelease)
            }
            }.padding(14).nativeFXRack()
        }
    }
    private var gateEditor: some View {
        VStack(spacing: 16) {
            Toggle(enabledTitle, isOn: Binding(get: { settings.gateEnabled == true }, set: { settings.gateEnabled = $0 }))
                .toggleStyle(.switch).tint(JarasTheme.green).mapFXMIDI(.enabled, name: "Enabled", range: 0...1)
            HStack(spacing: 12) {
            DynamicsThresholdMeter(track: audioTarget, effect: effectKey, threshold: $settings.gateParameters.threshold, compressor: false)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 22) {
                FXKnob("Attack", value: $settings.gateParameters.attack, range: 0...2, unit: "ms", multiplier: 1000, logarithmic: true, reset: 0.001, parameter: .gateAttack)
                FXKnob("Decay", value: $settings.gateParameters.decay, range: 0...2, unit: "ms", multiplier: 1000, logarithmic: true, reset: 0.02, parameter: .gateDecay)
                FXKnob("Hold", value: $settings.gateParameters.hold, range: 0...2, unit: "ms", multiplier: 1000, logarithmic: true, reset: 0.05, parameter: .gateHold)
                FXKnob("Release", value: $settings.gateParameters.release, range: 0...5, unit: "ms", multiplier: 1000, logarithmic: true, reset: 0.1, parameter: .gateRelease)
                FXKnob("High-pass", value: Binding(get: { settings.gateParameters.highPass }, set: { settings.gateParameters.highPass = min($0, settings.gateParameters.lowPass) }), range: 20...20000, unit: "Hz", logarithmic: true, reset: 20, parameter: .gateHighPass)
                FXKnob("Low-pass", value: Binding(get: { settings.gateParameters.lowPass }, set: { settings.gateParameters.lowPass = max($0, settings.gateParameters.highPass) }), range: 20...20000, unit: "Hz", logarithmic: true, reset: 20000, parameter: .gateLowPass)
            }
            }.padding(18).nativeFXRack()
        }
    }
    private var convolutionEditor: some View {
        let preset = Binding(
            get: { settings.convolutionParameters.impulsePath == nil ? settings.convolutionParameters.preset : -1 },
            set: { index in
                guard NativeConvolutionSettings.presets.indices.contains(index) else { return }
                settings.convolutionParameters.preset = index
                settings.convolutionParameters.impulsePath = nil
                impulseError = ""
            })
        return VStack(alignment: .leading, spacing: 12) {
            Toggle(enabledTitle, isOn: Binding(get: { settings.convolutionEnabled == true },
                                              set: { settings.convolutionEnabled = $0 }))
                .toggleStyle(.switch).tint(JarasTheme.green)
            HStack(spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Impulse response", selection: preset) {
                        ForEach(NativeConvolutionSettings.presets.indices, id: \.self) { index in
                            Text(verbatim: NativeConvolutionSettings.presets[index]).tag(index)
                        }
                        if let path = settings.convolutionParameters.impulsePath {
                            Text(verbatim: URL(fileURLWithPath: path).lastPathComponent).tag(-1)
                        }
                    }
                    Button("Load impulse response…") { choosingImpulse = true }.disabled(impulseBusy)
                    if !impulseError.isEmpty { Text(verbatim: impulseError).foregroundStyle(.red) }
                }
                Spacer()
                FXKnob("Mix", value: $settings.convolutionParameters.mix, range: 0...100, unit: "%", reset: 20)
            }.padding(18).nativeFXRack()
        }.fileImporter(isPresented: $choosingImpulse, allowedContentTypes: ["wav", "aiff", "aif"].compactMap { UTType(filenameExtension: $0) }) { result in
            switch result {
            case .success(let url): importImpulse(url)
            case .failure(let error): impulseError = error.localizedDescription
            }
        }
    }
    private func importImpulse(_ source: URL) {
        guard show.canControl(), let directory = drumAudio.mediaDirectory else {
            impulseError = String(localized: "Save the project before loading an impulse response.")
            return
        }
        impulseBusy = true
        impulseError = ""
        Task {
            defer { impulseBusy = false }
            do {
                let path = try await Task.detached(priority: .userInitiated) {
                    try ImpulseResponseImport.copy(source, to: directory)
                }.value
                let chain = clip.map { show.clipFXSettings($0) } ?? show.fxSettings(track)
                guard show.canControl(), show.snapshot.project.id == project, chain.inserted.contains(effectKey),
                      drumAudio.mediaDirectory == directory else {
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent(path))
                    return
                }
                settings.convolutionParameters.impulsePath = path
            } catch { impulseError = error.localizedDescription }
        }
    }
    private func importSample(_ source: URL) {
        guard show.canControl(), let directory = StemAudioPlayback.shared.mediaDirectory else {
            sampleError = String(localized: "Save the project before loading a sample."); return
        }
        sampleBusy = true; sampleError = ""
        Task {
            defer { sampleBusy = false }
            do {
                let path = try await Task.detached(priority: .userInitiated) { try TriggerSampleImport.copy(source, to: directory) }.value
                let chain = clip.map { show.clipFXSettings($0) } ?? show.fxSettings(track)
                guard show.snapshot.project.id == project, chain.inserted.contains(effectKey) else {
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent(path)); return
                }
                settings.triggerParameters.samplePath = path
            } catch { sampleError = error.localizedDescription }
        }
    }
    private var equalizer: some View {
        HStack(spacing: 10) {
            VStack(spacing: 0) {
                TrackPeakReadout(peak: eqMeter.peakHold, minimumDB: 0)
                    .frame(height: 12)
                HStack(spacing: 2) {
                    MixerFaderDecibelScale(showsNegativeSigns: true).frame(width: 25)
                    MixerFaderMeter(meter: eqMeter, vertical: true, showsGainReduction: false)
                        .frame(width: MixerMeterStyle.railThickness).padding(.vertical, 8)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("EQ output meter")
            }
            .frame(maxHeight: .infinity)
            equalizerControls
        }
    }

    private var equalizerControls: some View {
        VStack(spacing: 10) {
            HStack { Toggle(enabledTitle, isOn: $settings.eqEnabled).mapFXMIDI(.enabled, name: "Enabled", range: 0...1); Spacer(); channelControls("EQ") }
            GeometryReader { geometry in
                ZStack {
                    Canvas { context, size in
                        context.fill(Path(CGRect(origin: .zero, size: size)),
                            with: .linearGradient(Gradient(colors: NativeFXAppearance.plum.reversed()),
                                startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
                        for hz in [Double](arrayLiteral: 20,50,100,200,500,1000,2000,5000,10000,20000) {
                            let x = log(hz / 20) / log(1000) * size.width
                            var line = Path(); line.move(to: CGPoint(x: x, y: 0)); line.addLine(to: CGPoint(x: x, y: size.height))
                            context.stroke(line, with: .color(JarasTheme.line), lineWidth: 0.5)
                            context.draw(Text(hz >= 1000 ? "\(Int(hz/1000))k" : "\(Int(hz))").font(.jarasSystem(size: 9)).foregroundColor(JarasTheme.secondary), at: CGPoint(x: min(size.width-14,max(14,x)), y: size.height-8))
                        }
                        for gain in stride(from: -24, through: 24, by: 6) {
                            let y = (24 - Double(gain)) / 48 * size.height
                            var line = Path(); line.move(to: CGPoint(x: 0, y: y)); line.addLine(to: CGPoint(x: size.width, y: y))
                            context.stroke(line, with: .color(gain == 0 ? JarasTheme.secondary : JarasTheme.line), lineWidth: gain == 0 ? 1 : 0.5)
                        }
                    }
                    EQRTAOverlay(audio: drumAudio, target: audioTarget, effect: effectKey, meter: eqMeter).equatable()
                    EQResponsePlot(bands: settings.bands, enabled: settings.eqEnabled, selected: selected,
                                   sampleRate: drumAudio.processingSampleRate).equatable()
                    #if os(iOS)
                    Color.clear.contentShape(Rectangle())
                        .gesture(SpatialTapGesture(count: 2).onEnded {
                            addBand(at: $0.location, in: geometry.size)
                        })
                    #endif
                    ForEach(Array(settings.bands.enumerated()), id: \.element.id) { index, band in
                        let x = log(band.frequency / 20) / log(1000) * geometry.size.width
                        let y = (24 - band.graphGain) / 48 * geometry.size.height
                        let color = settings.eqEnabled && band.enabled ? EQResponsePlot.bandColor(index) : JarasTheme.secondary
                        Circle().fill(color).frame(width: 12, height: 12)
                            .overlay(Circle().strokeBorder(selected == band.id ? Color.white : color.opacity(0.5), lineWidth: selected == band.id ? 2 : 1))
                            .frame(width: 26, height: 26).contentShape(Circle())
                            #if os(iOS)
                            .overlay(FXTouchDrag(began: { _ in selected = band.id }, changed: { point, _ in
                                guard let index = settings.bands.firstIndex(where: { $0.id == band.id }) else { return }
                                let current = settings.bands[index]
                                let px = log(current.frequency / 20) / log(1000) * geometry.size.width + point.x - 13
                                let py = (24 - current.graphGain) / 48 * geometry.size.height + point.y - 13
                                var updated = current
                                updated.frequency = min(20000, max(20, 20 * pow(1000, Double(px / geometry.size.width))))
                                if !updated.type.hasSuffix("Cut") { updated.gain = min(24, max(-24, 24 - py / geometry.size.height * 48)) }
                                if updated != current { settings.bands[index] = updated }
                            }, ended: {}))
                            .position(x: x, y: y)
                            #else
                            .position(x: x, y: y)
                            .onTapGesture(count: 2) {
                                guard let index = settings.bands.firstIndex(where: { $0.id == band.id }) else { return }
                                selected = band.id
                                settings.bands[index].gain = 0
                            }
                            .onTapGesture { selected = band.id }
                            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("eqPlot")).onChanged { event in
                                guard let index = settings.bands.firstIndex(where: { $0.id == band.id }) else { return }
                                if eqGesture.session == nil { beginEQGesture(band.id) }
                                var updated = settings.bands[index]
                                updated.frequency = min(20000, max(20, 20 * pow(1000.0, Double(event.location.x / geometry.size.width))))
                                if !updated.type.hasSuffix("Cut") { updated.gain = min(24, max(-24, 24 - event.location.y / geometry.size.height * 48)) }
                                guard updated != settings.bands[index] else { return }
                                settings.bands[index] = updated
                                previewEQGesture()
                            }.onEnded { _ in endEQGesture() })
                            #endif
                            .jarasHelp(String(format: "%.0f Hz · %.1f dB", band.frequency, band.gain))
                    }
                }.coordinateSpace(name: "eqPlot").clipped().cornerRadius(6)
                #if os(macOS)
                .background(EQGraphInput(bands: settings.bands, addBand: addBand, removeSelectedBand: removeSelectedBand) { id, steps in
                    guard let index = settings.bands.firstIndex(where: { $0.id == id }) else { return }
                    selected = id
                    if settings.bands[index].type.hasSuffix("Cut") {
                        let slopes = [6, 12, 24, 36, 48, 72, 96, 192]
                        let current = slopes.firstIndex(of: settings.bands[index].slope) ?? 1
                        settings.bands[index].slope = slopes[min(slopes.count - 1, max(0, current + steps))]
                    } else {
                        settings.bands[index].q = min(18, max(0.1, settings.bands[index].q * pow(1.12, Double(steps))))
                    }
                })
                #endif
            }
            #if os(macOS)
            Text("Double-click the graph to add a band.").font(.jarasCaption2).foregroundStyle(JarasTheme.secondary)
            #endif
            VStack(spacing: 10) {
                if let selected, let band = settings.bands.first(where: { $0.id == selected }) {
                    let sorted = settings.bands.sorted { $0.frequency < $1.frequency }
                    HStack {
                        Picker(String("Band"), selection: self.$selected) { ForEach(Array(settings.bands.enumerated()), id: \.element.id) { index, band in Text("\(index+1)").tag(Optional(band.id)) } }.frame(width: 90)
                        Picker(String("Type"), selection: bandValue(band, \.type)) {
                            Text(verbatim: "Bell").tag("bell")
                            if sorted.first?.id == selected || band.type == "lowCut" || band.type == "lowShelf" {
                                Text(verbatim: "Low Cut").tag("lowCut"); Text(verbatim: "Low Shelf").tag("lowShelf")
                            }
                            if sorted.last?.id == selected || band.type == "highCut" || band.type == "highShelf" {
                                Text(verbatim: "High Cut").tag("highCut"); Text(verbatim: "High Shelf").tag("highShelf")
                            }
                        }.frame(width: 150).mapFXMIDI(.bandType, name: "Type", range: 0...Double(bandTypes(sorted, selected: selected).count - 1), band: selected, choices: bandTypes(sorted, selected: selected))
                        if band.type.hasSuffix("Cut") {
                            Picker(String("Slope"), selection: bandValue(band, \.slope)) { ForEach([6,12,24,36,48,72,96,192], id: \.self) { slope in Text(verbatim: slope == 192 ? "Brickwall" : "\(slope) dB/oct").tag(slope) } }.jarasHelp("Brickwall uses a 192 dB/oct low-latency filter.").mapFXMIDI(.bandSlope, name: "Slope", range: 0...7, band: selected)
                        }
                        Spacer()
                        Button { removeSelectedBand() } label: { Image(systemName: "trash") }
                            .jarasHelp("Remove band")
                            #if os(iOS)
                            .keyboardShortcut(.delete, modifiers: [])
                            #endif
                    }
                    HStack {
                        control("Frequency", parameter: .bandFrequency, band: selected, value: bandValue(band, \.frequency), range: 20...20000, suffix: "Hz")
                        control("Gain", parameter: .bandGain, band: selected, value: bandValue(band, \.gain), range: -24...24, suffix: "dB").disabled(band.type.hasSuffix("Cut"))
                        control("Q", parameter: .bandQ, band: selected, value: bandValue(band, \.q), range: 0.1...18, suffix: "").disabled(band.type.hasSuffix("Cut"))
                    }
                }
            }.frame(height: 76, alignment: .top)
        }
    }

    private func bandValue<Value>(_ band: EQBand, _ property: WritableKeyPath<EQBand, Value>) -> Binding<Value> {
        // A native control can outlive a band while SwiftUI updates the inspector.
        Binding(get: {
            (settings.bands.first(where: { $0.id == band.id }) ?? band)[keyPath: property]
        }, set: { value in
            guard let index = settings.bands.firstIndex(where: { $0.id == band.id }) else { return }
            settings.bands[index][keyPath: property] = value
        })
    }

    private func addBand(at point: CGPoint, in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let frequency = 20 * pow(1000, Double(min(1, max(0, point.x / size.width))))
        let band = EQBand(graphFrequency: frequency,
                          gain: 24 - point.y / size.height * 48)
        settings.bands.append(band); selected = band.id
    }

    @discardableResult private func removeSelectedBand() -> Bool {
        guard let selected, let index = settings.bands.firstIndex(where: { $0.id == selected }) else { return false }
        settings.bands.remove(at: index)
        self.selected = settings.bands.first?.id
        return true
    }
    private func bandTypes(_ sorted: [EQBand], selected: UUID) -> [String] {
        var types = ["bell"]
        let current = sorted.first(where: { $0.id == selected })?.type
        if sorted.first?.id == selected || current == "lowCut" || current == "lowShelf" { types += ["lowCut", "lowShelf"] }
        if sorted.last?.id == selected || current == "highCut" || current == "highShelf" { types += ["highCut", "highShelf"] }
        return types
    }
    private func control(_ label: String, parameter: NativeFXParameter.Key, band: UUID, value: Binding<Double>, range: ClosedRange<Double>, scale: Double = 1, suffix: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack { Text(verbatim: label).font(.jarasCaption); Spacer(); Text(String(format: "%.1f %@", value.wrappedValue * scale, suffix)).font(.jarasSystem(size: 10, design: .monospaced)) }
            #if os(macOS)
            EQBandFader(label: label, value: value, range: range).frame(height: 24)
            #else
            Slider(value: value, in: range, onEditingChanged: { editing in
                if editing { beginEQGesture(band) }
                else { endEQGesture() }
            })
            .tint(JarasTheme.green)
            .onChange(of: value.wrappedValue) { _ in previewEQGesture() }
            #endif
        }.mapFXMIDI(parameter, name: label, range: range, band: band)
    }
}

#if os(macOS)
private struct EQBandFader: NSViewRepresentable {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSSlider {
        let slider = NSSlider(frame: .zero)
        slider.cell = FaderCell()
        slider.isContinuous = true
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.change(_:))
        slider.trackFillColor = NSColor(JarasTheme.green)
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.parent = self
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.doubleValue = value
        slider.isEnabled = context.environment.isEnabled
        slider.setAccessibilityLabel(JarasLocalization.string(label))
    }

    final class Coordinator: NSObject {
        var parent: EQBandFader
        init(_ parent: EQBandFader) { self.parent = parent }
        @objc func change(_ slider: NSSlider) { parent.value = slider.doubleValue }
    }

    private final class FaderCell: NSSliderCell {
        private lazy var normal = gradient(top: MixerFaderThumbStyle.faceTop, bottom: MixerFaderThumbStyle.faceBottom)
        private lazy var active = gradient(top: 0xffdf61, bottom: 0xc99622)

        private func gradient(top: UInt32, bottom: UInt32) -> CGGradient? {
            let colors = [top, bottom].map(MixerMeterStyle.cgColor)
            return CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: nil)
        }

        override func drawKnob(_ knobRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext,
                  let fill = isHighlighted ? active : normal else { super.drawKnob(knobRect); return }
            let size = MixerFaderThumbStyle.size(vertical: false)
            let mark = MixerFaderThumbStyle.markSize(vertical: false)
            let outline = MixerFaderThumbStyle.outline(in: CGRect(origin: .zero, size: size), vertical: false)
            let top = controlView?.isFlipped == true ? CGFloat.zero : size.height
            context.saveGState()
            context.setAlpha(isEnabled ? 1 : 0.4)
            context.translateBy(x: knobRect.midX - size.width / 2, y: knobRect.midY - size.height / 2)
            context.saveGState()
            context.addPath(outline)
            context.clip()
            context.drawLinearGradient(fill, start: CGPoint(x: 0, y: top), end: CGPoint(x: 0, y: size.height - top), options: [])
            context.restoreGState()
            context.addPath(outline)
            context.setLineWidth(MixerFaderThumbStyle.outlineWidth)
            context.setLineJoin(.round)
            context.setStrokeColor(MixerMeterStyle.cgColor(isHighlighted ? 0xffec9c : MixerFaderThumbStyle.rim))
            context.strokePath()
            context.setFillColor(MixerMeterStyle.cgColor(isHighlighted ? 0x42310b : MixerFaderThumbStyle.mark))
            context.fill(CGRect(x: (size.width - mark.width) / 2, y: (size.height - mark.height) / 2,
                                width: mark.width, height: mark.height))
            context.restoreGState()
        }
    }
}
#endif

private struct GraphicEQFader: View {
    let parameter: NativeCreativeEffect.Parameter
    @Binding var value: Double
    @GestureState private var dragging = false

    private var output: Bool { parameter.key == "output" }
    private var accent: Color { output ? NativeFXAppearance.mint : NativeFXAppearance.violet }
    private var gain: String { value == 0 ? "0" : String(format: "%+.1f", value) }

    var body: some View {
        VStack(spacing: 0) {
            Text(verbatim: gain).monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
                .foregroundStyle(value == 0 ? JarasTheme.secondary : accent)
                .frame(height: 22)
            GeometryReader { geometry in
                let travel = max(1, geometry.size.height - 10)
                let x = geometry.size.width / 2
                let center = geometry.size.height / 2
                let position = 5 + travel * (1 - (value - parameter.range.lowerBound) /
                                            (parameter.range.upperBound - parameter.range.lowerBound))
                ZStack {
                    Rectangle().fill(Color.black.opacity(0.63))
                        .frame(width: 4, height: travel).position(x: x, y: center)
                    Rectangle().fill(accent.opacity(0.63))
                        .frame(width: 2, height: abs(center - position))
                        .position(x: x, y: (center + position) / 2)
                    RoundedRectangle(cornerRadius: 2)
                        .fill(LinearGradient(colors: [accent.opacity(0.85), Color(hex: 0x393146)],
                                             startPoint: .top, endPoint: .bottom))
                        .overlay { RoundedRectangle(cornerRadius: 2).strokeBorder(accent.opacity(dragging ? 1 : 0.54)) }
                        .overlay { Rectangle().fill(Color.white.opacity(0.79)).frame(height: 1).padding(.horizontal, 3) }
                        .frame(width: min(16, max(6, geometry.size.width - 5)), height: 9)
                        .position(x: x, y: position)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 3)
                    .updating($dragging) { _, active, _ in active = true }
                    .onChanged { event in
                        let fraction = min(1, max(0, 1 - (event.location.y - 5) / travel))
                        let range = parameter.range
                        setGain(range.lowerBound + fraction * (range.upperBound - range.lowerBound))
                    })
                .onTapGesture(count: 2) { value = parameter.initial }
            }.frame(height: 146)
            Text(verbatim: output ? "Output" : parameter.title).lineLimit(1).minimumScaleFactor(0.65)
                .foregroundStyle(output ? accent : Color.white.opacity(0.84))
                .padding(.horizontal, 1.5)
                .frame(height: 24)
        }
        .font(.jarasSystem(size: 9, weight: .medium))
        .frame(maxWidth: .infinity)
        .background(dragging ? accent.opacity(0.08) : .clear)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: output ? "Output" : parameter.title + " Hz"))
        .accessibilityValue(Text(verbatim: gain + " dB"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: setGain(value + 0.1)
            case .decrement: setGain(value - 0.1)
            @unknown default: break
            }
        }
    }

    private func setGain(_ next: Double) {
        value = min(parameter.range.upperBound, max(parameter.range.lowerBound, (next * 10).rounded() / 10))
    }
}

@MainActor private final class EQEditorGesture {
    private(set) var session: UUID?
    private(set) var graphOrigin: EQBand?
    private var lastPreview = -Double.infinity

    func begin(band: EQBand, onGraph: Bool, session: UUID) {
        self.session = session
        graphOrigin = onGraph ? band : nil
        lastPreview = -.infinity
    }

    func shouldPreview() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPreview >= 1.0 / 60 else { return false }
        lastPreview = now
        return true
    }

    func end() {
        session = nil
        graphOrigin = nil
    }
}

private struct EQResponsePlot: View, Equatable {
    let bands: [EQBand]
    let enabled: Bool
    let selected: UUID?
    let sampleRate: Double
    private static let palette: [Color] = [
        NativeFXAppearance.violet, Color(hex: 0x63c9af), Color(hex: 0x73aafa),
        Color(hex: 0xef8581), Color(hex: 0xdc83d6), Color(hex: 0xa6cb75),
        Color(hex: 0x71ccd9), Color(hex: 0xe1a66c)
    ]
    static func bandColor(_ index: Int) -> Color { palette[index % palette.count] }
    var body: some View {
        Canvas(rendersAsynchronously: true) { context, size in
            guard size.width > 0, size.height > 0 else { return }
            let rate = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 48000
            let curves = bands.enumerated().compactMap { index, band in
                band.enabled ? (index, EQResponseCurve(coefficients: band.coefficients(rate: rate), rate: rate)) : nil
            }
            var paths = Array(repeating: Path(), count: curves.count)
            var response = Path()
            let steps = max(1, Int(ceil(size.width / 2)))
            func addPoint(_ db: Double, x: CGFloat, step: Int, to path: inout Path) {
                let point = CGPoint(x: x, y: (24 - min(120, max(-120, db))) / 48 * size.height)
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            for step in 0...steps {
                let fraction = Double(step) / Double(steps)
                let x = size.width * fraction
                let phase = EQResponseCurve.Phase(frequency: min(20000 * pow(1000.0, fraction - 1), rate * 0.499), rate: rate)
                var total = 0.0
                // Bypass keeps the drawn curves (dimmed); it only mutes the audio.
                for index in curves.indices {
                    let db = curves[index].1.response(at: phase)
                    addPoint(db, x: x, step: step, to: &paths[index])
                    total += db
                }
                addPoint(total, x: x, step: step, to: &response)
            }
            let middle = size.height / 2
            let dim = enabled ? 1.0 : 0.4
            for index in paths.indices {
                var fill = paths[index]
                fill.addLine(to: CGPoint(x: size.width, y: middle))
                fill.addLine(to: CGPoint(x: 0, y: middle))
                fill.closeSubpath()
                let bandIndex = curves[index].0
                let color = Self.bandColor(bandIndex)
                context.fill(fill, with: .color(color.opacity((bands[bandIndex].id == selected ? 0.25 : 0.10) * dim)))
            }
            for index in paths.indices {
                context.stroke(paths[index], with: .color(Self.bandColor(curves[index].0).opacity(0.8 * dim)), lineWidth: 1)
            }
            let color = enabled ? Color(hex: 0xf5c673) : JarasTheme.secondary
            context.stroke(response, with: .color(color), lineWidth: 2)
        }.allowsHitTesting(false)
    }
}
#if !os(macOS)
/// Touch item manager. macOS uses TrackFXChainView for both tracks and items.
struct ClipFXChainEditor: View {
    // Project edits only: a modal must not rebuild on every playback tick.
    let show: ShowController
    @ObservedObject private var project: ShowProjectPresentation
    let clip: UUID
    let close: () -> Void
    init(show: ShowController, clip: UUID, close: @escaping () -> Void) {
        self.show = show; self.clip = clip; self.close = close
        _project = ObservedObject(wrappedValue: show.projectPresentation)
    }
    @State private var selected: String?
    @State private var libraryVisible = true
    @AppStorage(JarasInterfaceTheme.preferenceKey) private var theme = JarasInterfaceTheme.defaultTheme
    @State private var libraryWidth = 310.0
    private var settings: NativeFXSettings { show.clipFXSettings(clip) }
    private var effects: [String] { settings.clipEffectKeys }
    private func title(_ effect: String) -> String {
        settings.externalPlugins?.first(where: { $0.effectKey == effect })?.name
            ?? JarasLocalization.string(settings.kind(of: effect))
    }
    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(JarasLocalization.string("FX Manager") + " - " + (FXModelLookup.clip(clip, in: show.snapshot.project)?.name ?? "—"))
                    .font(.jarasHeadline).lineLimit(1)
                Spacer()
                Button(action: close) { Image(systemName: "xmark").frame(width: 32, height: 32).contentShape(Rectangle()) }
                    .buttonStyle(.plain).jarasHelp("Close")
            }
            HStack(spacing: 12) {
                ResizableWorkspaceLibrary(theme: theme, show: show, width: libraryWidth, maximumWidth: 385,
                                          preferredWidth: $libraryWidth, pluginsOnly: true)
                    .frame(width: libraryWidth)
                    .frame(width: libraryVisible ? libraryWidth : 0, alignment: .leading)
                    .clipped().allowsHitTesting(libraryVisible).accessibilityHidden(!libraryVisible)
                VStack(spacing: 8) {
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(effects, id: \.self) { effect in
                                HStack(spacing: 4) {
                                    Button { show.toggleClipFXBypass(clip, effect: effect) } label: {
                                        Text("By").font(.jarasSystem(size: 11, weight: .semibold)).frame(width: 34, height: 34)
                                            .background(settings.isEnabled(effect) ? Color.white.opacity(0.12) : Color.red.opacity(0.75))
                                            .cornerRadius(3).contentShape(Rectangle())
                                    }.buttonStyle(.plain).accessibilityLabel(Text("Bypass") + Text(" · " + title(effect)))
                                    Button { selected = effect } label: {
                                        HStack(spacing: 4) {
                                            Text(verbatim: title(effect)).font(.jarasSystem(size: 12, weight: .semibold)).lineLimit(1)
                                            Spacer(minLength: 0)
                                            Image(systemName: "line.3.horizontal").font(.jarasSystem(size: 11)).foregroundStyle(JarasTheme.secondary)
                                        }.frame(maxWidth: .infinity, minHeight: 34, alignment: .leading).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                        .onDrag { ClipFXReorderPayload(project: show.snapshot.project.id, clip: clip, effect: effect).provider() }
                                }.padding(.horizontal, 4)
                                    .background(selected == effect ? JarasTheme.green.opacity(0.3) : Color.clear)
                                    .cornerRadius(4)
                                    .onDrop(of: [ClipFXReorderPayload.type], delegate: ClipFXReorderDrop(show: show, project: show.snapshot.project.id,
                                        clip: clip, target: effect, next: effects.drop(while: { $0 != effect }).dropFirst().first, selected: $selected))
                            }
                            Color.clear.frame(height: 24).contentShape(Rectangle())
                                .onDrop(of: [ClipFXReorderPayload.type], delegate: ClipFXReorderDrop(show: show, project: show.snapshot.project.id,
                                    clip: clip, target: nil, next: nil, selected: $selected))
                        }
                    }
                    HStack {
                        Button(libraryVisible ? LocalizedStringKey("Hide") : LocalizedStringKey("Show")) { libraryVisible.toggle() }
                            .frame(maxWidth: .infinity).accessibilityIdentifier("item-fx-library-toggle")
                        Button("Remove") {
                            if let selected { show.removeClipFX(clip, effect: selected) }
                        }.disabled(selected == nil).frame(maxWidth: .infinity)
                    }.buttonStyle(.bordered)
                }.frame(width: 180)
                    .modifier(LibraryItemEffectDrop(show: show, clip: clip, selected: $selected))
                Divider()
                Group {
                    if let selected, effects.contains(selected) {
                        FXEditor(show: show, track: nil, clip: clip, clipChainEditor: true, effect: selected, close: close).id(selected)
                    } else { Color.clear }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.padding(20).frame(minWidth: 840, idealWidth: 940, maxWidth: .infinity, minHeight: 540, idealHeight: 560, maxHeight: .infinity)
            .background(JarasTheme.panel).foregroundStyle(JarasTheme.text)
            .onAppear { if selected == nil { selected = effects.first } }
            .onChange(of: effects) { available in
                if selected.map({ !available.contains($0) }) ?? true { selected = available.last }
            }
    }
}
struct ClipFXReorderPayload: Codable {
    static let type = "com.catlive.item-fx-order"
    let project: UUID
    let clip: UUID
    let effect: String
    func provider() -> NSItemProvider {
        let data = (try? JSONEncoder().encode(self)) ?? Data()
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: Self.type, visibility: .all) { completion in
            completion(data, nil); return nil
        }
        return provider
    }
    static func effect(from data: Data, project: UUID, clip: UUID) -> String? {
        guard let value = try? JSONDecoder().decode(Self.self, from: data), value.project == project, value.clip == clip else { return nil }
        return value.effect
    }
}
struct ClipFXReorderDrop: DropDelegate {
    let show: ShowController
    let project: UUID
    let clip: UUID?
    let target: String?
    let next: String?
    var rowHeight: CGFloat = 34
    @Binding var selected: String?
    func validateDrop(info: DropInfo) -> Bool {
        clip != nil && show.snapshot.project.id == project && info.hasItemsConforming(to: [ClipFXReorderPayload.type])
    }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        guard let clip, validateDrop(info: info), let provider = info.itemProviders(for: [ClipFXReorderPayload.type]).first else { return false }
        let before = target != nil && info.location.y > rowHeight / 2 ? next : target
        provider.loadDataRepresentation(forTypeIdentifier: ClipFXReorderPayload.type) { data, _ in
            guard let data, let effect = ClipFXReorderPayload.effect(from: data, project: project, clip: clip) else { return }
            Task { @MainActor in
                guard show.snapshot.project.id == project,
                      let moved = show.reorderClipFX(clip, effect: effect, before: before) else { return }
                selected = moved
            }
        }
        return true
    }
}

#endif

#if os(macOS)
import AppKit
private struct EQGraphInput: NSViewRepresentable {
    let bands: [EQBand]
    let addBand: (CGPoint, CGSize) -> Void
    let removeSelectedBand: () -> Bool
    let adjust: (UUID, Int) -> Void
    func makeNSView(context: Context) -> EQGraphInputView { EQGraphInputView() }
    func updateNSView(_ view: EQGraphInputView, context: Context) {
        view.bands = bands
        view.addBand = addBand
        view.removeSelectedBand = removeSelectedBand
        view.adjust = adjust
    }
}
private final class EQGraphInputView: NSView {
    var bands: [EQBand] = []
    var addBand: ((CGPoint, CGSize) -> Void)?
    var removeSelectedBand: (() -> Bool)?
    var adjust: ((UUID, Int) -> Void)?
    private var pendingBand: CGPoint?
    private var held: UUID?
    private var remainder: CGFloat = 0
    private var monitor: Any?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        pendingBand = nil; held = nil; remainder = 0
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .scrollWheel, .keyDown]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }
    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window,
              event.type == .leftMouseDown || window.isKeyWindow,
              window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor else {
            pendingBand = nil; held = nil; remainder = 0
            return event
        }
        if event.type == .keyDown {
            let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
            guard modifiers.isEmpty, event.keyCode == 51 || event.keyCode == 117,
                  !(window.firstResponder is NSTextView) else { return event }
            if event.isARepeat { return nil }
            return removeSelectedBand?() == true ? nil : event
        }
        if event.type == .leftMouseDown {
            pendingBand = nil; held = nil; remainder = 0
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point), visibleRect.contains(point) else { return event }
            held = bands.reversed().first { band in
                let x = log(band.frequency / 20) / log(1000) * bounds.width
                let y = (24 - band.graphGain) / 48 * bounds.height
                return hypot(point.x - x, point.y - y) <= 13
            }?.id
            if held == nil, event.clickCount == 2, !event.modifierFlags.contains(.control) {
                pendingBand = point
            }
            return event
        }
        if event.type == .leftMouseDragged {
            if let pendingBand {
                let point = convert(event.locationInWindow, from: nil)
                if hypot(point.x - pendingBand.x, point.y - pendingBand.y) >= 4 { self.pendingBand = nil }
            }
            return event
        }
        if event.type == .leftMouseUp {
            defer { pendingBand = nil; held = nil; remainder = 0 }
            if let pendingBand {
                let point = convert(event.locationInWindow, from: nil)
                if hypot(point.x - pendingBand.x, point.y - pendingBand.y) < 4 {
                    let size = bounds.size
                    // Let AppKit finish dispatching the click before updating the editor.
                    DispatchQueue.main.async { [weak self, weak window] in
                        guard let self, let window, self.window === window, window.isKeyWindow,
                              window.attachedSheet == nil, !self.isHiddenOrHasHiddenAncestor else { return }
                        self.addBand?(pendingBand, size)
                    }
                }
            }
            return event
        }
        guard let held = self.held, NSEvent.pressedMouseButtons & 1 != 0,
              self.bands.contains(where: { $0.id == held }) else { return event }
        guard event.momentumPhase.isEmpty else { return nil }
        let delta = event.scrollingDeltaY
        guard delta.isFinite else { return nil }
        self.remainder += event.hasPreciseScrollingDeltas ? delta / 10 : (delta == 0 ? 0 : delta > 0 ? 1 : -1)
        let steps = Int(self.remainder.rounded(.towardZero))
        if steps != 0 { self.remainder -= CGFloat(steps); self.adjust?(held, steps) }
        return nil
    }
    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}
#endif

private struct TriggerSampleStatus: View {
    let target: UUID?
    let effect: String
    @State private var message: String?
    private let clock = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()
    var body: some View {
        Group {
            if let message { Text(LocalizedStringKey(message)).font(.jarasCaption).foregroundStyle(.red) }
        }.onAppear { refresh() }.onReceive(clock) { _ in refresh() }
    }
    private func refresh() { message = StemAudioPlayback.shared.effectSampleError(target, effect: effect) }
}
