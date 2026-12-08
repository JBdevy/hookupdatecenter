import SwiftUI
import Darwin

enum ResourceMemoryScope { case application, device }

@MainActor private final class ResourceUsage: ObservableObject {
    @Published private(set) var cpu: Double?
    @Published private(set) var ram: Double?
    @Published private(set) var totalRam: Double?
    @Published private(set) var disk: Double?
    #if os(macOS)
    struct DiskThroughput: Equatable {
        let read: Int
        let write: Int
    }
    @Published private(set) var diskThroughput: DiskThroughput?
    #endif
    let memoryScope: ResourceMemoryScope
    let showsTotalMemory: Bool
    init(memoryScope: ResourceMemoryScope, showsTotalMemory: Bool) {
        self.memoryScope = memoryScope
        self.showsTotalMemory = showsTotalMemory
    }
    private var previous: (wall: Double, cpu: Double)?
    func sample() {
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            let total = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
                + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
            let now = ProcessInfo.processInfo.systemUptime
            if let previous, now > previous.wall {
                cpu = min(100, max(0, (total - previous.cpu) / (now - previous.wall) * 100 / Double(max(1, ProcessInfo.processInfo.activeProcessorCount))))
            }
            previous = (now, total)
        } else { cpu = nil }
        if memoryScope == .device || showsTotalMemory {
            let deviceRam = Self.deviceMemoryPercent()
            if showsTotalMemory { totalRam = deviceRam }
            if memoryScope == .device { ram = deviceRam; return }
        }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        if result == KERN_SUCCESS {
            ram = min(100, max(0, Double(info.phys_footprint) / Double(ProcessInfo.processInfo.physicalMemory) * 100))
        } else { ram = nil }

    }
    static func deviceMemoryPercent() -> Double? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var info = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        var pageSize: vm_size_t = 0
        guard host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        guard result == KERN_SUCCESS, total > 0 else { return nil }
        // Darwin includes speculative pages in free_count; do not subtract them twice.
        let free = Double(info.free_count) * Double(pageSize)
        return min(100, max(0, (total - free) / total * 100))
    }
    func run() async {
        previous = nil
        while !Task.isCancelled {
            sample()
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
        }
    }
    func runDisk() async {
        var previous: (time: Double, occupied: Int64)?
        #if os(macOS)
        var previousTransfers: (time: Double, read: UInt64, write: UInt64)?
        #endif
        while !Task.isCancelled {
            let time = ProcessInfo.processInfo.systemUptime
            #if os(macOS)
            if previousTransfers.map({ time - $0.time >= 1 }) ?? true {
                var info = rusage_info_v2()
                let status = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                        proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0)
                    }
                }
                if status == 0 {
                    let read = info.ri_diskio_bytesread, write = info.ri_diskio_byteswritten
                    if let previousTransfers {
                        let elapsed = (time - previousTransfers.time) * 1024
                        let rates = DiskThroughput(
                            read: Int((Double(read >= previousTransfers.read ? read - previousTransfers.read : 0) / elapsed).rounded()),
                            write: Int((Double(write >= previousTransfers.write ? write - previousTransfers.write : 0) / elapsed).rounded()))
                        if rates != diskThroughput { diskThroughput = rates }
                    }
                    previousTransfers = (time, read, write)
                } else {
                    if diskThroughput != nil { diskThroughput = nil }
                    previousTransfers = nil
                }
            }
            #endif
            let occupied = JarasAudioDiskOccupiedNanoseconds()
            if occupied >= 0 {
                if let previous, time > previous.time {
                    let value = min(100, max(0, Double(occupied - previous.occupied) / 10_000_000 / (time - previous.time))).rounded()
                    if value != disk { disk = value }
                }
                previous = (time, occupied)
            }
            do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
        }
    }
}

@MainActor final class TransportMIDIActivity: ObservableObject {
    static let shared = TransportMIDIActivity()
    @Published private(set) var active = false
    private var lastEvent = 0.0
    private var release: Task<Void, Never>?

    func receive() {
        lastEvent = ProcessInfo.processInfo.systemUptime
        guard !active else { return }
        active = true
        release = Task {
            while !Task.isCancelled {
                let remaining = 0.20 - (ProcessInfo.processInfo.systemUptime - lastEvent)
                if remaining <= 0 { active = false; release = nil; return }
                do { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
                catch { return }
            }
        }
    }
}

enum TransportPanelColor: String, CaseIterable {
    static let key = "jaras.transport.panelColor"
    static let defaultColor: Self = .darkGray
    case darkGray, lightGray, purple, lilac, black, orange, blue, red

    static func resolved(_ preference: String) -> Self {
        Self(rawValue: preference) ?? defaultColor
    }

    var title: String {
        switch self {
        case .darkGray: return "Cinza Dark"
        case .lightGray: return "Cinza Light"
        case .purple: return "Purple"
        case .lilac: return "Lilac"
        case .black: return "Black"
        case .orange: return "Orange"
        case .blue: return "Blue"
        case .red: return "Red"
        }
    }

    var topColor: Color {
        switch self {
        case .darkGray: return Color(hex: 0x262626)
        case .lightGray: return Color(hex: 0x555555)
        case .purple: return JarasTheme.proTransportTop
        case .lilac: return Color(hex: 0x55445E)
        case .black: return .black
        case .orange: return Color(hex: 0x793919)
        case .blue: return Color(hex: 0x2E526D)
        case .red: return Color(hex: 0x6E1A1A)
        }
    }

    var gradient: Gradient {
        switch self {
        case .darkGray: return Gradient(colors: JarasTheme.desktopTransportGradient)
        case .lightGray: return Gradient(colors: [Color(hex: 0x555555), Color(hex: 0x414141)])
        case .purple: return JarasTheme.proTransportGradient
        case .lilac: return Gradient(colors: [topColor, Color(hex: 0xA384B4)])
        case .black: return Gradient(colors: [.black, .black])
        case .orange: return Gradient(colors: [topColor, Color(hex: 0xC26B2D)])
        case .blue: return Gradient(colors: [topColor, Color(hex: 0x93C5ED)])
        case .red: return Gradient(colors: [topColor, Color(hex: 0xC23B3B)])
        }
    }
}

// These read the colour preference themselves, so picking a colour redraws only
// the fill and not the transport, the workspace or the window that host it.
struct TransportPanelGradientFill: View {
    @AppStorage(TransportPanelColor.key) private var panelColor = ""
    var cornerRadius: CGFloat = 0
    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(LinearGradient(gradient: TransportPanelColor.resolved(panelColor).gradient,
                                 startPoint: .top, endPoint: .bottom))
    }
}
/// The transport colour picker. macOS opens it from the resource meters; the
/// native iPad transport opens it with a long press on the yellow BAR/BEAT
/// position readout instead.
struct TransportPanelColorMenu: ViewModifier {
    @AppStorage(TransportPanelColor.key) private var panelColor = ""
    var enabled = true
    func body(content: Content) -> some View {
        if enabled {
            content.contextMenu {
                ForEach(TransportPanelColor.allCases, id: \.self) { color in
                    Button { panelColor = color.rawValue } label: {
                        Label(color.title, systemImage: TransportPanelColor.resolved(panelColor) == color ? "checkmark" : "circle")
                    }
                }
            }
        } else {
            content
        }
    }
}
extension View {
    func transportPanelColorMenu(_ enabled: Bool = true) -> some View { modifier(TransportPanelColorMenu(enabled: enabled)) }
}
struct TransportPanelTopFill: View {
    @AppStorage(TransportPanelColor.key) private var panelColor = ""
    let inWorkspace: Bool
    let fallback: Color
    var body: some View { inWorkspace ? TransportPanelColor.resolved(panelColor).topColor : fallback }
}

struct TransportResourceMeters: View {
    enum Placement {
        case desktop, remote, nativeTransport, nativeFooter
    }

    @Environment(\.locale) private var locale
    static let width: CGFloat = 132
    var placement: Placement = .desktop
    @StateObject private var usage = ResourceUsage(memoryScope: .application, showsTotalMemory: false)
    private var compactLabels: Bool { placement == .nativeTransport || placement == .nativeFooter }
    private var showsDisk: Bool { placement == .desktop || placement == .nativeFooter }

    var body: some View {
        HStack(spacing: placement == .desktop ? 8 : 9) {
            if placement != .nativeFooter {
                cpuMeter
                ramMeter
            }
            if showsDisk {
                diskMeter
                midiMeter
            }
        }
        .frame(width: placement == .desktop ? 248 : Self.width)
        .frame(maxHeight: placement == .remote ? nil : .infinity)
        .contentShape(Rectangle())
        .transportPanelColorMenu(placement == .desktop)
        .task { if placement != .nativeFooter { await usage.run() } }
        .task { if showsDisk { await usage.runDisk() } }
    }

    private var cpuMeter: some View {
        Self.meter("CPU", value: usage.cpu, help: "CPU used by CatLive", compact: compactLabels)
            .resourceMeterTooltip("CPU \(Self.percent(usage.cpu))")
    }
    private var ramMeter: some View {
        Self.meter("RAM", value: usage.ram, help: "RAM used by CatLive", compact: compactLabels)
            .resourceMeterTooltip("RAM \(Self.percent(usage.ram))")
    }
    private var diskMeter: some View {
        let meter = Self.meter("HD", value: usage.disk, help: "Audio disk read and write load",
                               compact: compactLabels, warningAt: 90)
        #if os(macOS)
        let read = usage.diskThroughput.map { "\($0.read) KB/s" } ?? "—"
        let write = usage.diskThroughput.map { "\($0.write) KB/s" } ?? "—"
        let format = JarasLocalization.string("Read %@ · Write %@", language: locale.identifier)
        return meter.resourceMeterTooltip(String(format: format, read, write))
        #else
        return meter
        #endif
    }
    private var midiMeter: some View { MIDIMeter(compact: compactLabels) }

    private struct MIDIMeter: View {
        @ObservedObject private var activity = TransportMIDIActivity.shared
        let compact: Bool

        var body: some View {
            TransportResourceMeters.meter("MIDI", value: activity.active ? 100 : 0,
                                          help: "MIDI input activity", compact: compact)
        }
    }
    private static func percent(_ value: Double?) -> String {
        value.map { "\(Int($0.rounded()))%" } ?? "—"
    }

    private static func meter(_ label: String, value: Double?, help: String, compact: Bool,
                              warningAt: Double = .infinity) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: label)
                .font(compact ? .system(size: 7, weight: .semibold) : .jarasSystem(size: 8, weight: .semibold))
                .lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(JarasTheme.secondary).frame(width: 23, alignment: .leading)
            Capsule().fill(Color.white.opacity(0.15)).frame(height: 4)
                .overlay(alignment: .leading) {
                    if let value {
                        GeometryReader { rail in
                            Capsule().fill(value >= warningAt ? JarasTheme.liveOffRed : JarasTheme.green)
                                .frame(width: rail.size.width * CGFloat(min(100, max(0, value))) / 100)
                        }
                    }
                }
        }.frame(height: 10)
            .accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: label))
            .accessibilityValue(Text(verbatim: percent(value)))
            .jarasHelp(help)
    }
}
private extension View {
    @ViewBuilder func resourceMeterTooltip(_ title: String) -> some View {
        #if os(macOS)
        help(Text(verbatim: title))
        #else
        self
        #endif
    }
}

struct ResourceUsageView: View {
    @StateObject private var usage: ResourceUsage
    init(memoryScope: ResourceMemoryScope = .application, showsTotalMemory: Bool = false) {
        _usage = StateObject(wrappedValue: ResourceUsage(memoryScope: memoryScope, showsTotalMemory: showsTotalMemory))
    }
    var body: some View {
        HStack(spacing: 14) {
            indicator("CPU", value: usage.cpu)
            indicator("RAM", value: usage.ram).jarasHelp(usage.memoryScope == .device ? "Device RAM in use" : "RAM used by CatLive")
            if usage.showsTotalMemory {
                indicator("T-Ram", value: usage.totalRam).jarasHelp("Device RAM in use")
            }
        }.monospacedDigit().foregroundStyle(JarasTheme.secondary)
            .task { await usage.run() }
    }
    private func indicator(_ label: String, value: Double?) -> some View {
        // Reserve the largest reading, including the initial unavailable value.
        // The overlay updates without changing the footer's intrinsic width.
        Text(verbatim: "\(label) 100.0%").hidden()
            .overlay(alignment: .leading) {
                Text(verbatim: "\(label) \(percent(value))").lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
    }
    private func percent(_ value: Double?) -> String {
        value.map { String(format: "%.1f%%", $0) } ?? "—%"
    }
}
