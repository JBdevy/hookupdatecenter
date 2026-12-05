import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Changes are published only for controls and playback edges; the visible
/// displays read a monotonic clock without publishing a project update each tick.
@MainActor final class TeleprompterTimerController: NSObject, ObservableObject {
    static let shared = TeleprompterTimerController()
    @Published private(set) var state: TeleprompterTimer
    @Published private(set) var runID = UUID()
    private let defaults: UserDefaults
    private let now: () -> Double
    private static let preferenceKey = "jaras.teleprompter.timer"
    private struct Preferences: Codable, Equatable {
        var mode: TeleprompterTimerMode
        var targetSeconds: Int
        var initAutoEnabled: Bool
    }
    #if os(macOS)
    private var configuration: NSPanel?
    @Published private(set) var configurationOpen = false
    #endif
    init(defaults: UserDefaults = .standard, now: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.defaults = defaults; self.now = now
        if let data = defaults.data(forKey: Self.preferenceKey), let saved = try? JSONDecoder().decode(Preferences.self,from: data) {
            state = TeleprompterTimer(mode: saved.mode,targetSeconds: saved.targetSeconds,initAutoEnabled: saved.initAutoEnabled)
        } else { state = TeleprompterTimer(mode: .countdown) }
        super.init()
    }
    var running: Bool { state.running }
    var mode: TeleprompterTimerMode { state.mode }
    var targetSeconds: Double { Double(state.targetSeconds) }
    var initAutoEnabled: Bool { state.initAutoEnabled }
    var targetText: String { TeleprompterTimer.formatted(state.targetSeconds) }
    func displayText(spaced: Bool = false) -> String {
        let seconds = state.displaySeconds(at: now())
        let safe = seconds.isFinite ? max(-Double(Int.max / 2), min(Double(Int.max / 2), seconds)) : 0
        return TeleprompterTimer.formatted(Int(mode == .progressive ? floor(safe) : ceil(safe)), spaced: spaced)
    }
    func displayOpacity() -> Double {
        expired() && Int(now() * 2) % 2 != 0 ? 0.25 : 1
    }
    func expired() -> Bool { state.isExpired(at: now()) }
    @discardableResult func setTargetText(_ text: String) -> Bool {
        guard !running, let seconds = TeleprompterTimer.targetSeconds(from: text) else { return false }
        change { value in
            value.setTarget(seconds: seconds,at: now())
        }
        return true
    }
    func setMode(_ mode: TeleprompterTimerMode) {
        guard !running else { return }
        change { $0.setMode(mode,at: now()) }
    }
    func setInitAutoEnabled(_ enabled: Bool) { change { $0.setInitAutoEnabled(enabled) } }
    func start() { change { $0.start(at: now()) } }
    func stopAndReset(disarmAuto: Bool = true) { change { $0.stopAndReset(disarmAuto: disarmAuto) } }
    @discardableResult func stopAndReset(ifRunID id: UUID) -> Bool {
        guard running, runID == id else { return false }
        stopAndReset()
        return true
    }
    func observePlayback(_ snapshot: ShowSnapshot) {
        change { $0.observePlayback(project: snapshot.project.id,region: snapshot.transport.regionId,playing: snapshot.transport.playing,paused: snapshot.transport.paused == true,at: now()) }
    }
    private func change(_ mutation: (inout TeleprompterTimer) -> Void) {
        var next = state; mutation(&next)
        guard next != state else { return }
        let old = Preferences(mode: state.mode,targetSeconds: state.targetSeconds,initAutoEnabled: state.initAutoEnabled)
        let saved = Preferences(mode: next.mode,targetSeconds: next.targetSeconds,initAutoEnabled: next.initAutoEnabled)
        if next.running && !state.running { runID = UUID() }
        state = next
        if saved != old, let encoded = try? JSONEncoder().encode(saved) { defaults.set(encoded,forKey: Self.preferenceKey) }
    }
    func showConfiguration() {
        #if os(macOS)
        if let configuration {
            configuration.title = JarasLocalization.string("Timer")
            configuration.contentView?.isHidden = false
            ProjectionWindow.presentWorkspaceWindow(configuration, activates: false)
            if !configurationOpen { configurationOpen = true }
            return
        }
        let panel = NSPanel(contentRect: NSRect(x: 0,y: 0,width: 380,height: 445),styleMask: [.titled,.closable],backing: .buffered,defer: false)
        panel.title = JarasLocalization.string("Timer")
        panel.contentMinSize = NSSize(width: 340,height: 240); panel.level = .normal; panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: LocalizedTeleprompterTimer(controller: self))
        configuration = panel; panel.center()
        ProjectionWindow.presentWorkspaceWindow(panel, activates: false)
        configurationOpen = true
        #endif
    }
}

#if os(macOS)
extension TeleprompterTimerController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === configuration else { return }
        DispatchQueue.main.async { [weak configuration] in
            if let configuration, !configuration.isVisible { configuration.contentView?.isHidden = true }
        }
        configurationOpen = false
    }
}
#endif

private struct LocalizedTeleprompterTimer: View {
    let controller: TeleprompterTimerController
    @AppStorage("jaras.language") private var language = "en"
    var body: some View {
        TeleprompterTimerConfiguration(controller: controller)
            .environment(\.locale,Locale(identifier: language)).preferredColorScheme(.dark)
    }
}

struct TeleprompterTimerConfiguration: View {
    @ObservedObject var controller: TeleprompterTimerController
    @State private var digits = ["00","00","00"]
    @State private var field = 0
    @State private var caret = 0
    @State private var confirmStop = false
    @State private var stopRunID: UUID?
    var body: some View {
        VStack(spacing: 12) {
            Picker("Timer", selection: Binding(get: { controller.mode }, set: { controller.setMode($0) })) {
                Text("Progressive").tag(TeleprompterTimerMode.progressive)
                Text("Countdown").tag(TeleprompterTimerMode.countdown)
            }.pickerStyle(.segmented).disabled(controller.running)
            TimelineView(.periodic(from: .now,by: 0.5)) { _ in
                Text(controller.displayText()).font(.jarasSystem(size: 30,weight: .bold,design: .monospaced))
                    .foregroundStyle(controller.expired() ? Color.red : JarasTheme.green)
                    .opacity(controller.displayOpacity())
                    .frame(maxWidth: .infinity,minHeight: 48).background(JarasTheme.display).cornerRadius(6)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(JarasTheme.green))
            }
            if controller.mode == .countdown {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(0..<3,id: \.self) { index in
                        Button { field = index; caret = 0 } label: {
                            VStack(spacing: 4) {
                                Text(LocalizedStringKey(["Hours","Minutes","Seconds"][index])).font(.jarasCaption)
                                Text(digits[index]).font(.jarasSystem(size: 24,weight: .semibold,design: .monospaced))
                            }.frame(maxWidth: .infinity,minHeight: 52).contentShape(Rectangle())
                        }.buttonStyle(.plain).padding(4).background(JarasTheme.display).cornerRadius(6)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(field == index ? JarasTheme.yellow : JarasTheme.line))
                    }
                }
                TimerNumberPad(edit: edit)
            }
            .disabled(controller.running)
            }
            HStack(spacing: 10) {
                Button(controller.running ? "Stop" : "Start") {
                    if controller.running { stopRunID = controller.runID; confirmStop = true } else { controller.start() }
                }.buttonStyle(.borderedProminent).tint(controller.running ? .red : JarasTheme.green)
                Button { controller.setInitAutoEnabled(!controller.initAutoEnabled) } label: {
                    Text("INIT AUTO").foregroundStyle(controller.initAutoEnabled ? Color.black : JarasTheme.text)
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(controller.initAutoEnabled ? JarasTheme.green : JarasTheme.display,
                                    in: RoundedRectangle(cornerRadius: 6))
                }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(controller.initAutoEnabled ? .isSelected : [])
                    .jarasHelp("Start timer automatically when a song starts")
                Spacer(minLength: 0)
            }
        }.padding(16).background(JarasTheme.panel).foregroundStyle(JarasTheme.text)
            .onAppear { synchronizeDigits() }
            .onChange(of: controller.targetSeconds) { _ in synchronizeDigits() }
            .onChange(of: controller.runID) { _ in confirmStop = false; stopRunID = nil }
            .onChange(of: controller.running) { running in if !running { confirmStop = false; stopRunID = nil } }
            .alert("Stop timer?",isPresented: $confirmStop) {
                Button("Cancel",role: .cancel) { stopRunID = nil }
                Button("Stop timer",role: .destructive) {
                    if let stopRunID { controller.stopAndReset(ifRunID: stopRunID) }
                    stopRunID = nil
                }
            } message: { Text("The timer will stop and the current count will be reset.") }
    }
    private func synchronizeDigits() { digits = controller.targetText.components(separatedBy: ":") }
    private func edit(_ key: String) {
        var chars = Array(digits[field])
        if key == "Clear" { chars = ["0","0"]; caret = 0 }
        else if key == "⌫" { if caret > 0 { caret -= 1; chars[caret] = "0" } }
        else if let char = key.first {
            if caret == 2 { chars = [chars[1],char] }
            else { chars[caret] = char; caret += 1 }
        }
        digits[field] = String(format: "%02d",min(field == 0 ? 99 : 59,Int(String(chars)) ?? 0))
        controller.setTargetText(digits.joined(separator: ":"))
    }
}

struct TimerNumberPad: View {
    let edit: (String) -> Void

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 3), spacing: 5) {
            ForEach(["1", "2", "3", "4", "5", "6", "7", "8", "9", "Clear", "0", "⌫"], id: \.self) { key in
                Button { edit(key) } label: {
                    Text(LocalizedStringKey(key)).frame(maxWidth: .infinity, minHeight: 26).contentShape(Rectangle())
                }.buttonStyle(.bordered)
            }
        }
    }
}
