import SwiftUI

struct CreateTrackEditor: View {
    @ObservedObject var show: ShowController
    var afterTrack: UUID? = nil
    let close: () -> Void
    var created: ([UUID]) -> Void = { _ in }
    @State private var kind = TrackKind.standard
    @State private var name = ""
    @State private var countDraft = "1"
    @State private var inputChannels = 0
    @State private var invalidCount = false
    @State private var countShake = 0.0
    @State private var failure = ""
    @State private var isCreating = false
    @FocusState private var nameFocused: Bool
    private var specialTrackExists: Bool {
        kind != .standard && show.snapshot.project.songs.contains { $0.tracks.contains { $0.kind == kind } }
    }
    private var availableKinds: [TrackKind] {
        #if os(iOS)
        TrackKind.allCases.filter { $0 != .video && $0 != .timecode }
        #else
        TrackKind.allCases.filter { $0 != .video }
        #endif
    }
    private var unavailable: Bool { isCreating || specialTrackExists || !availableKinds.contains(kind) }
    private func trackKindLabel(_ kind: TrackKind) -> Text {
        kind == .click ? Text(verbatim: kind.title) : Text(LocalizedStringKey(kind.title))
    }
    private var trackKindPicker: some View {
        Picker("Type", selection: $kind) {
            ForEach(availableKinds, id: \.self) { kind in trackKindLabel(kind).tag(kind) }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Criar pista").font(.jarasTitle2.bold())
            #if os(macOS)
            HStack(spacing: 8) {
                Text("Type")
                Menu {
                    trackKindPicker.pickerStyle(.inline)
                } label: {
                    HStack(spacing: 8) {
                        trackKindLabel(kind)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }
                    .font(.jarasSystem(size: 12, weight: .semibold)).foregroundStyle(.black)
                    .padding(.horizontal, 9).frame(height: 26)
                    .background(JarasTheme.green, in: RoundedRectangle(cornerRadius: 6))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .accessibilityLabel("Type").accessibilityValue(trackKindLabel(kind))
            }
            #else
            trackKindPicker
                .pickerStyle(.menu).padding(10).frame(maxWidth: .infinity)
                .background(Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.white.opacity(0.25)))
                .tint(JarasTheme.green)
            #endif
            if kind == .standard {
                TextField("Nome da pista", text: $name).textFieldStyle(.roundedBorder)
                    .focused($nameFocused).onSubmit(create)
                HStack(spacing: 12) {
                    Spacer()
                    Text("Count")
                    TextField("1", text: $countDraft).textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing).frame(width: 62).accessibilityLabel("Count")
                        .onSubmit(create)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(invalidCount ? Color.red : .clear, lineWidth: 1.5))
                        .modifier(InputValidationShake(animatableData: countShake))
                }
                if inputChannels == 0 {
                    Text("No audio inputs available.").font(.jarasCaption).foregroundStyle(JarasTheme.secondary)
                }
                if invalidCount {
                    Text("Enter a positive whole number.").font(.jarasCaption).foregroundStyle(.red)
                }
            } else { trackKindLabel(kind).foregroundStyle(JarasTheme.secondary) }
            if !isCreating && specialTrackExists {
                Text(String(format: JarasLocalization.string("A %@ track already exists."), JarasLocalization.string(kind.title)))
                    .font(.jarasCaption).foregroundStyle(.orange)
            }
            if !failure.isEmpty { Text(LocalizedStringKey(failure)).font(.jarasCaption).foregroundStyle(.red) }
            HStack {
                Button("Cancelar", action: close).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Criar", action: create).keyboardShortcut(.defaultAction)
                    .disabled(unavailable || (kind == .standard && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }.buttonStyle(StageButtonStyle(color: JarasTheme.accent))
        }.padding(28).frame(width: 370).background(JarasTheme.panel).foregroundStyle(JarasTheme.text)
            .onAppear {
                refreshInputs()
                if name.isEmpty { name = String(format: JarasLocalization.string("Track %lld"), (show.current?.tracks.count ?? 0) + 1) }
                nameFocused = true
            }
            .onChange(of: kind) { _ in failure = ""; nameFocused = kind == .standard }
            .onReceive(AudioDeviceSettings.shared.$devices.dropFirst()) { _ in refreshInputs() }
            .onReceive(AudioDeviceSettings.shared.$inputUID.dropFirst()) { _ in refreshInputs() }
    }
    private func refreshInputs() {
        inputChannels = TrackRecording.shared.inputChannels
    }
    private func validateCount() -> Int? {
        guard let parsed = Int(countDraft.trimmingCharacters(in: .whitespacesAndNewlines)), parsed > 0 else {
            invalidCount = true
            withAnimation(.linear(duration: 0.32)) { countShake += 1 }
            return nil
        }
        invalidCount = false
        return parsed
    }
    private func create() {
        guard !unavailable else { return }
        let count: Int
        if kind == .standard { guard let value = validateCount() else { return }; count = value }
        else { count = 1 }
        let inputs: [OutputPatch]
        if kind == .standard && inputChannels > 0 {
            inputs = Array(repeating: OutputPatch(firstChannel: 1, channelCount: min(2, inputChannels)), count: count)
        } else { inputs = [] }
        isCreating = true
        let ids = show.addTracks(name: kind == .standard ? name : kind.title, role: kind == .standard ? .other : TrackRole(rawValue: kind.rawValue), count: count, inputPatches: inputs, after: afterTrack)
        guard !ids.isEmpty else {
            isCreating = false
            failure = show.message
            return
        }
        created(ids); close()
    }
}
