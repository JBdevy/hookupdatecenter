import SwiftUI

struct MediaProcessingFormatEditor: View {
    let scope: String
    @AppStorage private var format: AudioExportFormat
    @AppStorage private var bits: Int
    @AppStorage private var bitrate: Int

    init(scope: String) {
        self.scope = scope
        let value = MediaProcessingFormat.load(scope)
        let prefix = "jaras.media." + scope + "."
        _format = AppStorage(wrappedValue: value.format, prefix + "format")
        _bits = AppStorage(wrappedValue: value.bitDepth, prefix + "bits")
        _bitrate = AppStorage(wrappedValue: value.bitrate, prefix + "bitrate")
    }

    var body: some View {
        HStack(spacing: 14) {
            Text("Format")
            Picker("Format", selection: $format) {
                ForEach(AudioExportFormat.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().frame(width: 140)
            if format == .mp3 {
                Picker("Quality", selection: $bitrate) {
                    ForEach(MediaProcessingFormat.mp3Bitrates, id: \.self) { Text("\($0) kbps").tag($0) }
                }.labelsHidden().frame(width: 160)
            } else {
                Picker("Bit depth", selection: $bits) {
                    Text("16-bit PCM").tag(16); Text("24-bit PCM").tag(24); Text("32-bit PCM").tag(32)
                }.labelsHidden().frame(width: 160)
            }
        }
    }
}

struct TransportRecordFormatMenu: View {
    @AppStorage("jaras.media.record.format") private var format = AudioExportFormat.wav
    @AppStorage("jaras.media.record.bits") private var bits = 24
    @AppStorage("jaras.media.record.bitrate") private var bitrate = 320

    var body: some View {
        Menu("Format") {
            ForEach(AudioExportFormat.allCases, id: \.self) { candidate in
                Menu(candidate.rawValue) {
                    if candidate == .mp3 {
                        ForEach(MediaProcessingFormat.mp3Bitrates, id: \.self) { rate in
                            Button {
                                bitrate = rate
                                format = candidate
                            } label: { option("\(rate) kbps", selected: format == candidate && bitrate == rate) }
                        }
                    } else {
                        ForEach([16, 24, 32], id: \.self) { depth in
                            Button {
                                bits = depth
                                format = candidate
                            } label: { option("\(depth)-bit PCM", selected: format == candidate && bits == depth) }
                        }
                    }
                }
            }
        }.accessibilityIdentifier("transport-record-format")
    }

    @ViewBuilder private func option(_ title: String, selected: Bool) -> some View {
        if selected { Label(LocalizedStringKey(title), systemImage: "checkmark") }
        else { Text(LocalizedStringKey(title)) }
    }
}
