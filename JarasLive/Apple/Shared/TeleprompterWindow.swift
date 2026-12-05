import SwiftUI
#if os(macOS)
import AppKit
private typealias TPPlatformFont = NSFont
#else
import UIKit
private typealias TPPlatformFont = UIFont
#endif

// One native layout for Mac and iPad: settings and geometry follow the same formulas.
private struct TeleprompterScrollingPage<Current: View, Previous: View, Next: View>: View {
    let cue: TeleprompterLyricScroll
    let height: CGFloat
    @ViewBuilder var current: (CGFloat) -> Current
    @ViewBuilder var previous: () -> Previous
    @ViewBuilder var next: () -> Next
    @State private var receivedAt = ProcessInfo.processInfo.systemUptime
    @State private var anchor: TeleprompterLyricScroll?

    var body: some View {
        let previousPage = previous(), nextPage = next()
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !cue.playing)) { _ in
            let dt = anchor == cue ? min(0.25, ProcessInfo.processInfo.systemUptime - receivedAt) : 0
            let offset = CGFloat(cue.offset(advancingBy: dt)) * height
            ZStack {
                if offset > 0 { previousPage.offset(y: offset - height) }
                current(CGFloat(cue.entryWeight(at: cue.elapsed + (cue.playing ? dt : 0)))).offset(y: offset)
                if offset < 0 { nextPage.offset(y: height + offset) }
            }.frame(height: height).clipped()
        }
        .onAppear { anchor = cue; receivedAt = ProcessInfo.processInfo.systemUptime }
        .onChange(of: cue) { value in anchor = value; receivedAt = ProcessInfo.processInfo.systemUptime }
    }
}

struct TeleprompterProjectionLayout<Media: View>: View {
    let content: DAWRemoteTeleprompter
    let fullscreen: Bool
    let timerValue: () -> (text: String, opacity: Double, expired: Bool)
    @ViewBuilder let media: () -> Media
    private var settings: TeleprompterSettings { content.resolvedSettings }
    private var preview: Bool { settings.displaysPreview(content.preview) }
    var body: some View {
        GeometryReader { geometry in
            if settings.isClear && !preview {
                media().frame(width: geometry.size.width, height: geometry.size.height).scaleEffect(settings.mediaScale / 100).frame(width: geometry.size.width, height: geometry.size.height).clipped()
                    .overlay(alignment: .bottom) { if content.loopActive == true { loopBar } }
            }
            else {
                let animatedBorders = settings.rgbWindowBorderEnabled || settings.rgbClockBorderEnabled || settings.rgbTextBoxBorderEnabled || settings.rgbChordBorderEnabled
                TimelineView(.periodic(from: .now,by: animatedBorders ? 0.2 : 0.5)) { context in
                    VStack(spacing: 3) {
                        decorations(top: true,date: context.date,size: geometry.size)
                        GeometryReader { area in
                            ZStack {
                                Color.clear
                                if preview && settings.showsLyricsWithPreview {
                                    let landscape = geometry.size.width >= geometry.size.height
                                    let panel = CGSize(
                                        width: landscape ? max(1, (area.size.width - 8) / 2) : area.size.width,
                                        height: landscape ? area.size.height : max(1, (area.size.height - 8) / 2))
                                    let lyrics = lyricColumns(size: panel, landscape: false, date: context.date)
                                        .frame(width: panel.width, height: panel.height).clipped()
                                    if landscape {
                                        HStack(spacing: 8) { lyrics; previewGrid(size: panel) }
                                    } else {
                                        VStack(spacing: 8) { lyrics; previewGrid(size: panel) }
                                    }
                                } else if preview { previewGrid(size: area.size) }
                                else if !content.text.isEmpty { lyricColumns(size: area.size, landscape: geometry.size.width >= geometry.size.height, date: context.date) }
                            }.clipped()
                        }
                        decorations(top: false,date: context.date,size: geometry.size)
                    }.padding(fullscreen ? 0 : 3)
                        .background {
                            ZStack {
                                Color.black
                                if !preview { media().frame(width: geometry.size.width, height: geometry.size.height).scaleEffect(settings.mediaScale / 100).frame(width: geometry.size.width, height: geometry.size.height).clipped() }
                            }
                        }
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(settings.windowBorderEnabled ? border(settings.borderColor,rgb: settings.rgbWindowBorderEnabled,date: context.date) : .clear,lineWidth: 2))
                }
            }
        }.background(Color.black)
    }
    @ViewBuilder private func decorations(top: Bool, date: Date, size: CGSize) -> some View {
        let timerHere = settings.clockEnabled && settings.clockPosition.hasSuffix(top ? "top" : "bottom")
        let localHere = settings.localClockEnabled && (settings.clockEnabled ? timerHere : top)
        if timerHere || localHere { clockRow(date: date,size: size,timer: timerHere,local: localHere) }
        if !preview && settings.songNameEnabled && !content.song.isEmpty && settings.songNamePosition == (top ? "top" : "bottom") {
            title(content.song,color: settings.songNameColor,font: settings.songNameFontFamily,scale: settings.songNameScale)
        }
        if !preview && settings.queueNameEnabled && !content.queued.isEmpty && settings.queueNamePosition == (top ? "top" : "bottom") {
            title(content.queued,color: settings.queueNameColor,font: settings.queueNameFontFamily,scale: settings.queueNameScale)
        }
        if !preview && settings.chordsEnabled && !content.chords.isEmpty && settings.chordPosition == (top ? "top" : "bottom") {
            ItemTextColors.view(content.chordsStyled ?? content.chords, display: settings.display).font(tpFont(settings.chordFontFamily,size: settings.chordScale))
                .foregroundStyle(Color(hex: settings.chordColor)).lineLimit(2).minimumScaleFactor(0.4).padding(6)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(border(settings.chordColor,rgb: settings.rgbChordBorderEnabled,date: date),lineWidth: 1))
                .frame(maxWidth: .infinity)
        }
        if content.loopActive == true {
            if !top { loopBar }
        } else if !preview && settings.progressEnabled && settings.progressPosition == (top ? "top" : "bottom") {
            GeometryReader { bar in Color(hex: settings.progressColor).frame(width: bar.size.width * content.progress) }
                .frame(height: 5).background(Color.white.opacity(0.1))
        }
    }
    private var loopBar: some View {
        Text("Loop ativo").font(.system(size: 14, weight: .bold)).foregroundStyle(Color.black)
            .lineLimit(1).minimumScaleFactor(0.5).frame(maxWidth: .infinity).frame(height: 24)
            .background(Color(hex: 0xffff00))
    }
    private func clockRow(date: Date, size: CGSize, timer: Bool, local: Bool) -> some View {
        let width = max(1,size.width - 16), side = !settings.clockPosition.hasPrefix("center")
        let font = max(size.height > size.width ? 15 : 18,min(width / 11,size.height / 8) * settings.clockScale / 100)
        let localSideFont = font
        let localOnlyFont = max(10,min(24,size.height/28) * settings.localClockScale / 100)
        let height = !timer ? localOnlyFont + 10 : max(28,(side && local ? max(font,localSideFont) : font) + (side && local ? 10 : 18))
        // Keep a real clock column on narrow phone screens, including fullscreen.
        let timerLimit = compactPhone && local && !side ? max(1, width - 152) : width
        let timerWidth = min(timerLimit,max(118,tpTimerTextWidth(font) + 36))
        return ZStack {
            if side && timer && local {
                HStack(spacing: 8) {
                    if settings.clockPosition.hasPrefix("right") { localClock(date,font: localSideFont, fillWidth: true).frame(width: max(1, (width - 8) / 2)) }
                    timerText(font: font,date: date, fillWidth: true).frame(width: max(1, (width - 8) / 2))
                    if settings.clockPosition.hasPrefix("left") { localClock(date,font: localSideFont, fillWidth: true).frame(width: max(1, (width - 8) / 2)) }
                }
            } else {
                if timer {
                    timerText(font: font,date: date).frame(width: timerWidth)
                        .frame(maxWidth: .infinity,alignment: .center)
                }
                if local && !timer {
                    localClock(date,font: localOnlyFont).frame(maxWidth: .infinity, alignment: .center)
                } else if local {
                    let localWidth = timer ? max(0,(width-timerWidth)/2-8) : width
                    let localFont = max(10,min(24,size.height/28) * settings.localClockScale / 100)
                    HStack {
                        if settings.localClockPosition == "right" { Spacer(minLength: 0) }
                        localClock(date,font: localFont).frame(maxWidth: localWidth,alignment: settings.localClockPosition == "right" ? .trailing : .leading).clipped()
                        if settings.localClockPosition != "right" { Spacer(minLength: 0) }
                    }.frame(maxHeight: .infinity,alignment: settings.clockPosition.hasSuffix("bottom") ? .bottom : .top)
                }
            }
        }.frame(height: height).frame(maxWidth: .infinity)
    }
    private func timerText(font: CGFloat,date: Date, fillWidth: Bool = false) -> some View {
        Text(timerValue().text).opacity(timerValue().opacity).font(.custom("Arial-BoldMT",size: font)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.3)
            .foregroundStyle(Color(hex: timerValue().expired ? settings.clockExpiredColor : settings.clockColor)).padding(.horizontal,10).padding(.vertical,5)
            .frame(maxWidth: fillWidth ? .infinity : nil, maxHeight: fillWidth ? .infinity : nil)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(settings.clockBorderEnabled ? border(settings.clockBorderColor,rgb: settings.rgbClockBorderEnabled,date: date) : .clear,lineWidth: 1))
    }
    private func localClock(_ date: Date,font: CGFloat, fillWidth: Bool = false) -> some View {
        let values = Calendar.current.dateComponents([.hour,.minute,.second],from: date)
        return Text(String(format: "%02d:%02d:%02d",values.hour ?? 0,values.minute ?? 0,values.second ?? 0)).font(.custom("Arial-BoldMT",size: font)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.3)
            .foregroundStyle(Color(hex: settings.localClockColor)).padding(.horizontal,5).padding(.vertical,5)
            .frame(maxWidth: fillWidth ? .infinity : nil, maxHeight: fillWidth ? .infinity : nil)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(settings.localClockBorderEnabled ? border(settings.localClockBorderColor,rgb: settings.rgbClockBorderEnabled,date: date) : .clear,lineWidth: 1))
            .padding(.horizontal,fullscreen && !compactPhone && !fillWidth ? 24 : 0)
    }
    private var compactPhone: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone
        #else
        return false
        #endif
    }
    private func title(_ text: String,color: UInt32,font: String,scale: Double) -> some View {
        Text(settings.display(text)).font(tpFont(font,size: 22 * scale / 100)).foregroundStyle(Color(hex: color))
            .lineLimit(1).minimumScaleFactor(0.5).frame(maxWidth: .infinity)
    }
    @ViewBuilder private func lyricColumns(size: CGSize, landscape: Bool, date: Date) -> some View {
        let text = content.textStyled ?? content.text
        if settings.lyricMode == "verticalScroll", let cue = content.lyricScroll, cue.valid {
            TeleprompterScrollingPage(cue: cue, height: size.height) { entryWeight in
                lyricPage(text, size: size, landscape: landscape, date: date, bordered: false, topWeight: entryWeight)
            } previous: {
                if let previous = cue.previousText {
                    lyricPage(previous, size: size, landscape: landscape, date: date, bordered: false)
                }
            } next: {
                if let next = cue.nextText {
                    lyricPage(next, size: size, landscape: landscape, date: date, bordered: false, topWeight: 1)
                }
            }
            .overlay {
                if settings.textBoxEnabled {
                    let columns = ItemTextColors.columns(text).count
                    let stroke = border(settings.textBoxColor, rgb: settings.rgbTextBoxBorderEnabled, date: date)
                    if columns == 2 && landscape {
                        HStack(spacing: 8) { ForEach(0..<2, id: \.self) { _ in RoundedRectangle(cornerRadius: 6).stroke(stroke, lineWidth: 2) } }
                    } else {
                        VStack(spacing: 8) { ForEach(0..<columns, id: \.self) { _ in RoundedRectangle(cornerRadius: 6).stroke(stroke, lineWidth: 2) } }
                    }
                }
            }
        } else {
            lyricPage(text, size: size, landscape: landscape, date: date, bordered: true)
        }
    }
    @ViewBuilder private func lyricPage(_ text: String, size: CGSize, landscape: Bool, date: Date, bordered: Bool, topWeight: CGFloat = 0) -> some View {
        let columns = ItemTextColors.columns(text)
        if columns.count == 2 {
            if landscape {
                HStack(spacing: 8) {
                    ForEach(0..<2, id: \.self) { index in
                        lyricText(columns[index], size: CGSize(width: max(1, (size.width-8)/2), height: size.height), date: date, bordered: bordered, topWeight: topWeight)
                    }
                }
            } else {
                VStack(spacing: 8) {
                    ForEach(0..<2, id: \.self) { index in
                        lyricText(columns[index], size: CGSize(width: size.width, height: max(1, (size.height-8)/2)), date: date, bordered: bordered, topWeight: topWeight)
                    }
                }
            }
        } else { lyricText(columns[0], size: size, date: date, bordered: bordered, topWeight: topWeight) }
    }
    private func lyricText(_ value: String, size: CGSize,date: Date, bordered: Bool, topWeight: CGFloat) -> some View {
        let text = settings.display(ItemTextColors.plain(value))
        let lines = text.components(separatedBy: .newlines)
        #if os(macOS)
        let native = tpFontNames[settings.fontFamily]?.compactMap { NSFont(name: $0, size: 100) }.first ?? NSFont.systemFont(ofSize: 100, weight: .bold)
        #else
        let native = tpFontNames[settings.fontFamily]?.compactMap { UIFont(name: $0, size: 100) }.first ?? UIFont.boldSystemFont(ofSize: 100)
        #endif
        let longest = max(1, lines.map { ($0 as NSString).size(withAttributes: [.font: native]).width }.max() ?? 1)
        let font = max(1,min(max(1,size.width-16) / longest * 100,max(1,size.height-12) / (Double(max(1,lines.count))*1.2)) * settings.textScale / 100)
        let alignment: Alignment = settings.textAlignment == "left" ? .leading : settings.textAlignment == "right" ? .trailing : .center
        let textAlignment: TextAlignment = settings.textAlignment == "left" ? .leading : settings.textAlignment == "right" ? .trailing : .center
        return ItemTextColors.view(value, display: settings.display).font(tpFont(settings.fontFamily,size: font)).foregroundStyle(Color(hex: settings.textColor))
            .multilineTextAlignment(textAlignment).lineLimit(nil).minimumScaleFactor(0.3).padding(6)
            .alignmentGuide(VerticalAlignment.center) { dimensions in
                dimensions[VerticalAlignment.center] + topWeight * max(0, size.height - dimensions.height) / 2
            }
            .frame(width: max(1,size.width),height: max(1,size.height),alignment: alignment)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(bordered && settings.textBoxEnabled ? border(settings.textBoxColor,rgb: settings.rgbTextBoxBorderEnabled,date: date) : .clear,lineWidth: 2))
            .frame(maxWidth: .infinity,maxHeight: .infinity,alignment: alignment)
    }
    private func previewGrid(size: CGSize) -> some View {
        let blocks = content.blocks.prefix(4).map { source in
            guard source.scrollsWithSetlist == true else { return source }
            var block = source
            let rowHeight = 8 + max(12, 16 * settings.previewScale / 100) * 1.2
            block.rows = Array(source.rows.prefix(max(1, Int((size.height - 28) / rowHeight))))
            return block
        }
        let columns = min(2, max(1, blocks.count))
        let rowCount = max(1, (blocks.count + columns - 1) / columns)
        let width = max(1, (size.width - 12 - CGFloat(columns - 1) * 8) / CGFloat(columns))
        let layout = tpPreviewLayout(blocks: blocks.map { (previewHeading($0), previewTitles($0)) },
            settings: settings, columns: columns, width: max(1, width - 18),
            height: max(1, size.height - 12 - CGFloat(rowCount - 1) * 8))
        // Explicit cells prevent old geometry surviving a preview/page change.
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(0..<rowCount, id: \.self) { row in
                HStack(alignment: .top, spacing: 8) {
                    ForEach(Array(blocks.dropFirst(row * columns).prefix(columns))) { block in
                        previewBlock(block, width: width, height: layout.heights[row], font: layout.font)
                    }
                }
            }
        }.padding(6).frame(width: max(1, size.width), height: max(1, size.height), alignment: .topLeading)
            .clipped().transaction { $0.animation = nil }
    }
    private func previewHeading(_ block: DAWRemoteTeleprompter.Block) -> TPPreviewLine {
        let duration = block.rows.reduce(0) { $0 + $1.duration }
        return TPPreviewLine(name: settings.display(block.name),
            time: settings.previewBlockDurationEnabled && duration > 0 ? tpTime(Int(ceil(duration))) : "")
    }
    private func previewTitles(_ block: DAWRemoteTeleprompter.Block) -> [TPPreviewLine] {
        block.rows.map { song in
            TPPreviewLine(name: settings.display(song.name),
                time: settings.previewSongDurationEnabled && song.duration > 0 ? tpTime(Int(ceil(song.duration))) : "")
        }
    }
    private func previewLine(_ line: TPPreviewLine, font: CGFloat, block: Bool, played: Bool = false) -> some View {
        let nameScale = block ? settings.previewBlockNameScale : settings.previewScale
        let timeScale = block ? settings.previewBlockTimeScale : settings.previewRegionTimeScale
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(verbatim: line.name).font(tpFont(settings.previewFontFamily, size: max(1, font * nameScale / 100)))
                .underline(!block && settings.previewUnderlineEnabled).strikethrough(played)
                .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            if !line.time.isEmpty {
                Text(verbatim: line.time).font(tpFont(settings.previewFontFamily, size: max(1, font * timeScale / 100)))
                    .strikethrough(played)
                    .monospacedDigit().lineLimit(1).fixedSize()
            }
        }
    }
    private func previewBlock(_ block: DAWRemoteTeleprompter.Block, width: CGFloat, height: CGFloat, font: CGFloat) -> some View {
        let heading = previewHeading(block)
        let titles = previewTitles(block)
        return VStack(alignment: .leading, spacing: 4) {
            if !heading.name.isEmpty {
                previewLine(heading, font: font, block: true)
                    .foregroundStyle(Color(hex: block.nameColor ?? 0x69ed91))
                Rectangle().fill(Color(hex: block.color).opacity(0.85)).frame(height: 2).padding(.vertical, 2)
            }
            ForEach(Array(block.rows.enumerated()), id: \.element.id) { index, song in
                previewLine(titles[index], font: font, block: false, played: song.liveExecuted == true)
                    .foregroundStyle(Color(hex: song.previewTextColor))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 3).padding(.bottom, 4)
                    .background(song.hasPlaybackHighlight ? Color(hex: song.playing == true ? 0x701818 : 0x665000) : .clear)
                    .overlay(alignment: .bottomLeading) {
                        if song.hasPlaybackHighlight {
                            GeometryReader { geometry in
                                Rectangle().fill(Color(hex: song.playing == true ? 0xff4040 : 0xffdf40))
                                    .frame(width: geometry.size.width * song.progressFraction, height: 3)
                            }.frame(height: 3)
                        }
                    }
            }
            Spacer(minLength: 0)
        }.multilineTextAlignment(.leading).padding(6)
            .frame(width: width, height: height, alignment: .topLeading)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(hex: block.color).opacity(0.7)))
            .clipped()
    }
    private func border(_ color: UInt32,rgb: Bool,date: Date) -> Color {
        rgb ? Color(hue: date.timeIntervalSince1970.truncatingRemainder(dividingBy: 6)/6,saturation: 0.9,brightness: 1) : Color(hex: color)
    }
}

/// Preview owns the projection first. A notice replaces the whole scene, so
/// legacy banner settings cannot leave clocks, lyrics or video behind it.
struct TeleprompterNoticeStage<Content: View, Notice: View>: View {
    let settings: TeleprompterSettings
    let preview: Bool
    let noticeActive: Bool
    @ViewBuilder let content: () -> Content
    @ViewBuilder let notice: () -> Notice
    private var showingNotice: Bool { noticeActive && !settings.displaysPreview(preview) }
    var body: some View {
        ZStack {
            if showingNotice { notice() }
            else { content() }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if showingNotice && settings.windowBorderEnabled {
                    TimelineView(.periodic(from: .now, by: settings.rgbWindowBorderEnabled ? 0.2 : 60)) { context in
                        let color = settings.rgbWindowBorderEnabled
                            ? Color(hue: context.date.timeIntervalSince1970.truncatingRemainder(dividingBy: 6) / 6, saturation: 0.9, brightness: 1)
                            : Color(hex: settings.borderColor)
                        RoundedRectangle(cornerRadius: 6).strokeBorder(color, lineWidth: 2)
                    }.allowsHitTesting(false)
                }
            }
    }
}

private let tpFontNames = ["arial":["Arial-BoldMT"],"segoe":["SegoeUI-Bold","HelveticaNeue-Bold"],"bahnschrift":["Bahnschrift","DINAlternate-Bold"],"verdana":["Verdana-Bold"],"tahoma":["Tahoma-Bold"],"georgia":["Georgia-Bold"],"trebuchet":["TrebuchetMS-Bold"],"impact":["Impact"],"mono":["CourierNewPS-BoldMT"]]
private struct TPPreviewLine {
    let name: String
    let time: String
}
private final class TPPreviewLayout: NSObject {
    let font: CGFloat
    let heights: [CGFloat]
    init(font: CGFloat, heights: [CGFloat]) { self.font = font; self.heights = heights }
}
private let tpPreviewLayoutCache: NSCache<NSString, TPPreviewLayout> = { let cache = NSCache<NSString, TPPreviewLayout>(); cache.countLimit = 256; return cache }()
private func tpPreviewLayout(blocks: [(TPPreviewLine, [TPPreviewLine])], settings: TeleprompterSettings, columns: Int, width: CGFloat, height: CGFloat) -> TPPreviewLayout {
    let family = settings.previewFontFamily
    let scales = [settings.previewScale, settings.previewRegionTimeScale, settings.previewBlockNameScale, settings.previewBlockTimeScale]
    var cacheParts: [String] = [family, String(columns), String(Double(width)), String(Double(height))]
    cacheParts.append(contentsOf: scales.map { String($0) })
    for (heading, songs) in blocks {
        for line in [heading] + songs { cacheParts.append(contentsOf: [line.name, line.time]) }
        cacheParts.append("\u{1e}")
    }
    let key = cacheParts.joined(separator: "\u{1f}") as NSString
    if let cached = tpPreviewLayoutCache.object(forKey: key) { return cached }
    let rows = max(1, (blocks.count + columns - 1) / columns)
    func nativeFont(_ size: CGFloat) -> TPPlatformFont {
        #if os(macOS)
        return tpFontNames[family]?.compactMap { NSFont(name: $0, size: size) }.first ?? NSFont.systemFont(ofSize: size, weight: .bold)
        #else
        return tpFontNames[family]?.compactMap { UIFont(name: $0, size: size) }.first ?? UIFont.boldSystemFont(ofSize: size)
        #endif
    }
    func rowHeights(_ size: CGFloat, scaled: Bool = false) -> [CGFloat] {
        let sizes = scales.map { max(1, scaled ? size * CGFloat($0 / 100) : size) }
        let fonts = sizes.map(nativeFont)
        func textHeight(_ line: TPPreviewLine, index: Int) -> CGFloat {
            let time = (line.time as NSString).size(withAttributes: [.font: fonts[index + 1]])
            let nameWidth = max(1, width - (line.time.isEmpty ? 0 : time.width + 5))
            let rect = (line.name as NSString).boundingRect(with: CGSize(width: nameWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: fonts[index]], context: nil)
            return ceil(max(min(rect.height, sizes[index] * 2.4), line.time.isEmpty ? 0 : time.height)) + 2
        }
        var heights = Array(repeating: CGFloat(16), count: rows)
        for (index, block) in blocks.enumerated() {
            let required = (block.0.name.isEmpty ? 0 : textHeight(block.0, index: 2) + 14) + block.1.reduce(0) { $0 + textHeight($1, index: 0) + 8 } + 16
            heights[index / columns] = max(heights[index / columns], required)
        }
        return heights
    }
    var low: CGFloat = 1, high: CGFloat = 96
    for _ in 0..<12 { let mid = (low + high) / 2; if rowHeights(mid).reduce(0, +) <= height { low = mid } else { high = mid } }
    let font = max(1, floor(low * 2) / 2), needed = rowHeights(font, scaled: true)
    // Give a dense row more space while preserving the 2 × 2 order and shared font.
    let total = max(1, needed.reduce(0, +))
    let result = TPPreviewLayout(font: font, heights: needed.map { max(1, height * $0 / total) })
    tpPreviewLayoutCache.setObject(result, forKey: key)
    return result
}
private func tpFont(_ name: String,size: CGFloat) -> Font {
    // Imported Windows families may not be installed on Mac/iOS. Choose their
    // native counterpart instead of making several menu choices all render as
    // the same default font. Use the original whenever it is available.

    if let font = tpFontNames[name]?.first(where: { tpFontAvailable($0, size: size) }) { return .custom(font,size: size) }
    return .system(size: size,weight: .bold,design: name == "mono" ? .monospaced : .default)
}
func tpNoticeFont(_ name: String,size: CGFloat) -> Font {
    let substitutes = ["Segoe UI": ["SegoeUI", "HelveticaNeue"], "Bahnschrift": ["Bahnschrift", "DINAlternate-Bold"]]
    if let font = substitutes[name]?.first(where: { tpFontAvailable($0, size: size) }) { return .custom(font,size: size) }
    return .custom(name,size: size)
}
private func tpTime(_ seconds: Int,spaced: Bool = false) -> String {
    let value = abs(seconds), separator = spaced ? " : " : ":"
    let time = String(format: "%02d%@%02d%@%02d",value/3600,separator,value/60%60,separator,value%60)
    return (seconds < 0 ? "−" : "") + time
}
private func tpFontAvailable(_ name: String, size: CGFloat) -> Bool {
    #if os(macOS)
    return NSFont(name: name, size: size) != nil
    #else
    return UIFont(name: name, size: size) != nil
    #endif
}
private func tpTimerTextWidth(_ size: CGFloat) -> CGFloat {
    #if os(macOS)
    let font = NSFont(name: "Arial-BoldMT", size: size) ?? NSFont.jarasBoldSystemFont(ofSize: size)
    #else
    let font = UIFont(name: "Arial-BoldMT", size: size) ?? UIFont.boldSystemFont(ofSize: size)
    #endif
    return ("-00 : 00 : 00" as NSString).size(withAttributes: [.font: font]).width
}

#if os(macOS)
import AppKit
import Combine
import UniformTypeIdentifiers

private struct TPPreviewSong: Identifiable, Equatable, Codable {
    let id: UUID
    let name: String
    let duration: Double
    let color: UInt32
    let unified: Bool
    let playlistEntry: UUID
    var liveExecuted = false
}
private struct TPPreviewBlock: Identifiable, Equatable, Codable {
    let id: String
    let name: String
    let color: UInt32
    var isSetlistBlock = true
    var songs: [TPPreviewSong] = []
    var duration = 0.0
}
private struct TPProjectionData: Equatable {
    var lyricScroll: TeleprompterLyricScroll?
    var text = "", chords = "", song = "", queued = ""
    var currentRegion: UUID?, queuedRegion: UUID?
    var progress = 0.0
    var loopActive = false
    var previewPlayback = TeleprompterPreviewPlayback()
    var preview: [TPPreviewBlock] = []
    var scrollsWithSetlist = false
    var previewPlaylist = false
    var followsSetlistColor = false
    @MainActor func previewColor(_ entry: TPPreviewSong, in block: TPPreviewBlock, settings: TeleprompterSettings) -> UInt32 {
        let setlist = teleprompterSetlistColor(playlist: previewPlaylist, unified: entry.unified,
            blockColor: followsSetlistColor && block.isSetlistBlock ? block.color : nil)
        if followsSetlistColor { return setlist }
        let regionColor = entry.id == currentRegion ? settings.highlightColor : entry.id == queuedRegion ? settings.queueNameColor : entry.color
        return settings.previewNameColor(region: regionColor, setlist: setlist)
    }
}
@MainActor private final class TPProjectionDisplay: ObservableObject {
    @Published var data = TPProjectionData()
    @Published var fullscreen = false
    @Published var previewActive = false
}
@MainActor private final class TPConfigSelection: ObservableObject {
    @Published var slot = 1
}
private struct LocalizedTeleprompterConfig: View {
    @ObservedObject var selection: TPConfigSelection
    let close: () -> Void
    @AppStorage("jaras.language") private var language = "en"
    var body: some View {
        VStack(spacing: 0) {
            Picker("Teleprompter", selection: $selection.slot) {
                Text("Teleprompter 1").tag(1)
                Text("Teleprompter 2").tag(2)
                Text("Messages").tag(3)
            }.pickerStyle(.segmented).padding(12)
            TeleprompterConfig(showingNotices: selection.slot == 3, showsClose: false, preferences: selection.slot == 2 ? .second : .shared, close: close)
        }
            .environment(\.locale, Locale(identifier: language)).preferredColorScheme(.dark)
    }
}

@MainActor final class TeleprompterWindow: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = TeleprompterWindow(index: 1)
    static let second = TeleprompterWindow(index: 2)
    let index: Int
    @Published private(set) var visible = false
    @Published private(set) var previewActive = false
    @Published private(set) var previewSlots = TeleprompterPreviewSlots.load()
    var previewPage: Int { previewSlots.selected }
    private var window: ProjectionWindow?
    private var remoteConfiguration: NSPanel?
    private var configuration: NSPanel?
    private let configSelection = TPConfigSelection()
    private weak var show: ShowController? {
        didSet {
            guard oldValue !== show else { return }
            focusObservation = show?.$focusedRegion.removeDuplicates().dropFirst().sink { [weak self] _ in
                guard let self, self.previewSlots.follow != nil,
                      self.visible || TeleprompterRemote.panel(self.index).enabled else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, let show = self.show else { return }
                    self.lastRemoteRefresh = 0
                    self.update(show.snapshot, revision: show.projectRevision)
                }
            }
        }
    }
    private var focusObservation: AnyCancellable?
    private let display = TPProjectionDisplay()
    private let preferences: TeleprompterPreferences
    private var video: VideoPlayback { index == 1 ? .teleprompter : .teleprompter2 }
    private var preferenceObservation: AnyCancellable?
    private var cachedProject: UUID?, cachedSong: UUID?, cachedPlaylist: UUID?
    private var cachedRevision: UInt64?
    private var cachedAllRegionsOrder = 0
    private var cachedLiveEnabled = false
    private var cachedLiveMarks: [UUID] = []
    private var lastRemoteRefresh = 0.0
    private var lyricCaption = TeleprompterChordNotation.Caption()
    private var chordCaption = TeleprompterChordNotation.Caption()
    private var cachedPreview: [TPPreviewBlock] = []
    init(index: Int) {
        self.index = index
        preferences = index == 1 ? .shared : .second
        super.init()
        preferenceObservation = preferences.$settings.dropFirst().map { _ in () }
            .merge(with: TeleprompterSetlistViewport.shared.objectWillChange.filter { [weak self] in
                self?.previewSlots.follow != nil || self?.display.data.previewPlaylist == true || self.map { TeleprompterRemote.panel($0.index).enabled } == true
            }).sink { [weak self] _ in
            guard self?.visible == true || (self.map { TeleprompterRemote.panel($0.index).enabled } ?? false) else { return }
            // Published sends before the stored profile changes. Read it on the
            // next main-queue turn so progress mode also changes while stopped.
            DispatchQueue.main.async { [weak self] in
                guard let self, let show = self.show else { return }
                self.lastRemoteRefresh = 0
                self.video.setProjectionEnabled(self.visible && !self.preferences.settings.displaysPreview(self.previewActive))
                self.update(show.snapshot,revision: show.projectRevision)
            }
        }
    }
    func toggle(show: ShowController) {
        if visible { window?.close(); return }
        self.show = show
        let window = ProjectionWindow(contentRect: NSRect(x: 0,y: 0,width: 800,height: 450),styleMask: [.titled,.closable,.resizable,.miniaturizable],backing: .buffered,defer: false)
        window.title = "Teleprompter \(index)"; window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 320,height: 180)
        window.followApplicationWindowOrder(); window.delegate = self
        let host = NSHostingView(rootView: TeleprompterProjectionView(index: index, display: display, preferences: preferences, video: video))
        if #available(macOS 13, *) { host.sizingOptions = [] }
        window.contentView = host
        self.window = window; visible = true; display.fullscreen = false
        if index == 2 { previewActive = Self.shared.previewActive; display.previewActive = previewActive }
        cachedRevision = nil
        window.restorePlacement(key: "jaras.teleprompterWindow.\(index)")
        ProjectionWindow.presentWorkspaceWindow(window, activates: false)
        display.fullscreen = window.isProjectionFullscreen
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, let show = self.show else { return }
            self.video.setProjectionEnabled(!self.preferences.settings.displaysPreview(self.previewActive))
            self.update(show.snapshot, revision: show.projectRevision)
        }
    }
    func togglePreview() {
        setPreview(!previewActive)
        if index == 1 { Self.second.setPreview(previewActive) }
    }
    private func setPreview(_ active: Bool) {
        previewActive = active
        display.previewActive = active
        video.setProjectionEnabled(visible && !preferences.settings.displaysPreview(active))
    }
    func selectPreviewPage(_ page: Int) {
        var slots = previewSlots
        slots.selected = min(TeleprompterPreviewSlots.slotCount - 1, max(0, page))
        slots.follow = nil
        setPreviewSlots(slots)
    }
    func advancePreviewSlot(_ slot: Int) {
        var slots = previewSlots
        slots.advance(slot)
        setPreviewSlots(slots)
    }
    func setPreviewFollow(_ follow: TeleprompterBlockFollow?) {
        var slots = previewSlots
        slots.follow = follow
        setPreviewSlots(slots)
    }
    private func setPreviewSlots(_ slots: TeleprompterPreviewSlots) {
        slots.save()
        for controller in [Self.shared, Self.second] {
            controller.previewSlots = slots
            if let show = controller.show {
                controller.lastRemoteRefresh = 0
                controller.update(show.snapshot, revision: show.projectRevision)
            }
        }
    }
    /// Setlist edits invalidate only the cached preview, without rescheduling audio.
    func invalidatePreview() { cachedRevision = nil }
    /// INIT AUTO observes only playback identity; closed projections do no content work.
    func update(_ snapshot: ShowSnapshot, revision: UInt64 = 0) {
        if index == 1 {
            TeleprompterTimerController.shared.observePlayback(snapshot)
            TPNoticeController.shared.observeTransport(playing: snapshot.transport.playing || snapshot.transport.subPlay.playing)
        }
        guard visible || TeleprompterRemote.panel(index).enabled else { return }
        if !visible {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastRemoteRefresh >= 0.1 else { return }
            lastRemoteRefresh = now
        }
        guard let originalSong = snapshot.project.songs.first(where: { $0.id == snapshot.transport.songId }) ?? snapshot.project.songs.first else {
            if display.data != TPProjectionData() { display.data = TPProjectionData() }
            TeleprompterRemote.panel(index).clear()
            return
        }
        let song = snapshot.transport.multiLoop?.projectionSong(originalSong) ?? originalSong
        let liveEnabled = snapshot.project.regionSetlist?.liveEnabled == true
        let liveMarks = snapshot.project.regionSetlist?.playedLiveRegionIDs ?? []
        let playlist = snapshot.project.regionSetlist?.playlists.first { $0.id == snapshot.project.regionSetlist?.selectedId && $0.songId == song.id }
        let order = playlist == nil && previewSlots.follow != nil ? UserDefaults.standard.integer(forKey: "jaras.setlist.allRegionsOrder") : 0
        if cachedPlaylist != playlist?.id || cachedAllRegionsOrder != order || cachedProject != snapshot.project.id || cachedSong != song.id || cachedRevision != revision || cachedLiveEnabled != liveEnabled || cachedLiveMarks != liveMarks {
            cachedLiveEnabled = liveEnabled; cachedLiveMarks = liveMarks
            cachedProject = snapshot.project.id; cachedSong = song.id; cachedRevision = revision
            cachedPlaylist = playlist?.id
            cachedAllRegionsOrder = order
            cachedPreview = preview(song: song,project: snapshot.project, allRegionsOrder: order)
        }
        if visible {
            video.setStretch(preferences.settings.stretchesMedia)
            video.update(snapshot, revision: revision)
        }
        let transport = snapshot.transport
        let position = transport.playing || transport.paused == true ? transport.position : transport.editPosition ?? transport.position
        let region = song.parts.filter { position >= $0.startTime && position < $0.endTime }
            .min { $0.endTime - $0.startTime < $1.endTime - $1.startTime }
        let queue = song.parts.first(where: { $0.id == transport.queuedRegionId })
        var next = TPProjectionData()
        next.loopActive = transport.loop.enabled
        next.song = region?.name ?? ""
        next.queued = queue?.name ?? snapshot.project.songs.first(where: { $0.id == transport.queue.songId })?.name ?? ""
        next.currentRegion = transport.playlistEntryId ?? region?.id; next.queuedRegion = transport.queuedPlaylistEntryId ?? queue?.id
        var lyricClip: AudioClip?, chordClip: AudioClip?
        var lyricTrack: Track?
        let lyricKind: TrackKind = index == 1 ? .teleprompt : .teleprompt2
        for track in song.tracks where !track.mute && (track.kind == lyricKind || track.kind == .chords) {
            let active = track.clips.lazy.filter { !$0.isProjectionMedia && $0.muted != true && position >= $0.startTime && position < $0.startTime + $0.duration }.max { $0.startTime < $1.startTime }
            if track.kind == lyricKind, lyricClip == nil, let active { lyricClip = active; lyricTrack = track }
            if track.kind == .chords, chordClip == nil { chordClip = active }
        }
        let semitones = TeleprompterChordNotation.semitones(in: song, transport: transport, at: position)
        let uppercase = preferences.settings.textCase == "uppercase"
        if preferences.settings.lyricMode == "verticalScroll" {
            next.lyricScroll = TeleprompterLyricScroll(clip: lyricClip, track: lyricTrack, position: position,
                                                        playing: transport.playing, semitones: semitones, uppercase: uppercase)
        }
        next.text = lyricCaption.update(lyricClip?.text, semitones: semitones, uppercase: uppercase)
        next.chords = chordCaption.update(chordClip?.text, semitones: semitones, uppercase: uppercase)
        if preferences.settings.progressEnabled,
           let clip = preferences.settings.progressMode == "chords" ? chordClip : lyricClip {
            // The bar needs smooth visible progress; other display fields update only at second/content boundaries.
            next.progress = (min(1,max(0,(position - clip.startTime) / clip.duration)) * 1000).rounded() / 1000
        }
        next.previewPlaylist = playlist != nil
        next.scrollsWithSetlist = playlist == nil && previewSlots.follow != nil
        let host = show?.snapshot.project.id == snapshot.project.id ? show : DAWRemoteHostBridge.documents?.show
        let focus = host?.focusedRegion ?? transport.playlistEntryId ?? transport.regionId
        next.preview = previewSlots.displayedBlocks(cachedPreview, inPlaylist: playlist != nil, selectedEntry: focus,
            firstVisible: TeleprompterSetlistViewport.shared.firstRow(project: snapshot.project.id, song: song.id),
            ungrouped: TPPreviewBlock(id: song.id.uuidString, name: "", color: 0xffea00, isSetlistBlock: false), rows: \.songs,
            matches: { $0.id == $1 || $0.playlistEntry == $1 })
        next.followsSetlistColor = next.previewPlaylist && UserDefaults.standard.bool(forKey: SetlistEntry.followBlockColorKey)
        next.previewPlayback = TeleprompterPreviewPlayback(song: song, transport: transport,
            playlist: snapshot.project.regionSetlist?.playlists.first { $0.id == snapshot.project.regionSetlist?.selectedId && $0.songId == song.id })
        if visible, display.data != next { display.data = next }
        if let window, display.fullscreen != window.isProjectionFullscreen { display.fullscreen = window.isProjectionFullscreen }
        if TeleprompterRemote.panel(index).enabled {
            let blocks = next.preview.map { block in
                TeleprompterRemoteBlock(name: block.name, color: block.color, duration: next.scrollsWithSetlist ? block.songs.reduce(0) { $0 + $1.duration } : block.duration, songs: block.songs.map {
                    TeleprompterRemoteSong(name: $0.name, color: next.previewColor($0, in: block, settings: preferences.settings), duration: $0.duration, liveExecuted: $0.liveExecuted,
                        playing: next.previewPlayback.playingEntry == $0.id, queued: next.previewPlayback.queuedEntry == $0.id,
                        playbackProgress: next.previewPlayback.progress(for: $0.id), followsSetlistColor: next.followsSetlistColor ? true : nil)
                }, nameColor: UInt32(AppearanceColor.shared("jaras.setlist.blockTextColor", default: 0x69ed91).value), scrollsWithSetlist: next.scrollsWithSetlist ? true : nil)
            }
            TeleprompterRemote.panel(index).update(text: next.text, chords: next.chords, song: next.song, queued: next.queued, progress: next.progress, preview: previewActive, blocks: blocks, snapshot: snapshot, lyricScroll: next.lyricScroll)
        }
    }
    private func preview(song: Song, project: Project, allRegionsOrder: Int) -> [TPPreviewBlock] {
        let state = project.regionSetlist ?? RegionSetlist()
        let played = SetlistLivePlaybackTracker.previewMarks(project: project)
        let playlist = state.playlists.first { $0.id == state.selectedId && $0.songId == song.id }
        let entries = TeleprompterPreviewEntry.make(song: song, playlist: playlist, allRegionsOrder: allRegionsOrder)
        let blocks = Dictionary(grouping: (state.blocks ?? []).filter { $0.songId == song.id && $0.playlistId == playlist?.id },by: \.beforeRegionId)
        var result = [TPPreviewBlock(id: song.id.uuidString,name: "",color: 0xffea00, isSetlistBlock: false)]
        for entry in entries {
            let region = entry.region
            for block in entry.blockAnchors.flatMap({ blocks[$0] ?? [] }) {
                result.append(TPPreviewBlock(id: block.id.uuidString,name: block.name,color: block.color))
            }
            let last = result.count - 1
            result[last].duration += region.endTime - region.startTime
            result[last].songs.append(TPPreviewSong(id: entry.id,name: region.displayName,duration: region.endTime-region.startTime,color: region.color ?? result[last].color, unified: region.parentRegionID != nil, playlistEntry: entry.playlistEntry,
                liveExecuted: played.contains(region.id)))
        }
        result += (blocks[nil] ?? []).map { TPPreviewBlock(id: $0.id.uuidString,name: $0.name,color: $0.color) }
        return result.filter { !$0.name.isEmpty || !$0.songs.isEmpty }
    }

    func showSettings() {
        if index == 2 { Self.shared.showSettings(initialSlot: 2); return }
        showSettings(initialSlot: 1)
    }
    private func showSettings(initialSlot: Int) {
        if configSelection.slot != initialSlot { configSelection.slot = initialSlot }
        if let configuration {
            ProjectionWindow.presentWorkspaceWindow(configuration)
            return
        }
        let panel = makeWorkspacePanel(title: JarasLocalization.string("Teleprompter settings"),
            size: NSSize(width: 760, height: 700), minimum: NSSize(width: 500, height: 520))
        panel.delegate = self
        let host = NSHostingView(rootView: LocalizedTeleprompterConfig(selection: configSelection, close: { [weak panel] in panel?.close() }).interfaceScaled())
        if #available(macOS 13, *) { host.sizingOptions = [] }
        panel.contentView = host
        InterfaceScaling.shared.register(panel)
        configuration = panel; panel.center(); ProjectionWindow.presentWorkspaceWindow(panel)
    }
    func configureRemote(show: ShowController, directory: URL?) {
        self.show = show
        TeleprompterRemote.panel(index).configure(directory: directory) { [weak self, weak show] in
            guard let self, let show else { return }
            self.update(show.snapshot, revision: show.projectRevision)
        }
    }
    func showRemote(show: ShowController, directory: URL?) {
        configureRemote(show: show, directory: directory)
        if let remoteConfiguration { ProjectionWindow.presentWorkspaceWindow(remoteConfiguration); return }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 420), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = JarasLocalization.string("TP Remoto"); panel.isReleasedWhenClosed = false
        panel.level = .normal
        panel.hidesOnDeactivate = false; panel.delegate = self
        let host = NSHostingView(rootView: TeleprompterRemoteView(close: { [weak panel] in panel?.close() }, remote: TeleprompterRemote.panel(index)).interfaceScaled())
        if #available(macOS 13, *) { host.sizingOptions = [] }
        panel.contentView = host
        InterfaceScaling.shared.register(panel)
        remoteConfiguration = panel; panel.center(); ProjectionWindow.presentWorkspaceWindow(panel)
    }
    func windowDidResize(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        if display.fullscreen != window.isProjectionFullscreen { display.fullscreen = window.isProjectionFullscreen }
    }
    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow else { return }
        if closed === window {
            visible = false; window = nil
            cachedPreview = []; cachedRevision = nil
            if !TeleprompterRemote.panel(index).enabled { show = nil }
            DispatchQueue.main.async { [weak self] in
                closed.contentView = nil
                if let self, self.window == nil { self.video.setProjectionEnabled(false) }
            }
        }
        // Configuration panels keep their controls and current channel between presentations.
    }
}

struct DesktopTeleprompterSelector: View {
    let show: ShowController
    let directory: URL?
    @ObservedObject private var first = TeleprompterWindow.shared
    @ObservedObject private var second = TeleprompterWindow.second
    @ObservedObject private var messages = TPNoticeController.shared.editorPresentation
    @ObservedObject private var timer = TeleprompterTimerController.shared

    private var timerActive: Bool { timer.configurationOpen || timer.running }
    private var active: Bool { first.visible || second.visible || messages.isOpen || timerActive }

    var body: some View {
        Menu {
            Button { first.toggle(show: show) } label: { menuItem("Teleprompter 1", active: first.visible) }
            Button { second.toggle(show: show) } label: { menuItem("Teleprompter 2", active: second.visible) }
            Button { TPNoticeController.shared.open() } label: { menuItem("Messages", active: messages.isOpen) }
            Button { timer.showConfiguration() } label: { menuItem("Timer", active: timerActive) }
            Divider()
            Menu("Configurações") {
                Button("Teleprompter 1") { first.showSettings() }
                Button("Teleprompter 2") { second.showSettings() }
            }
            Menu("TP Remoto") {
                Button("Teleprompter 1") { first.showRemote(show: show, directory: directory) }
                Button("Teleprompter 2") { second.showRemote(show: show, directory: directory) }
            }
        } label: {
            HStack(spacing: 5) {
                Text("Teleprompter").font(.jarasSystem(size: TimelineEditingBarMetrics.labelSize, weight: .semibold))
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }.modifier(DesktopToolbarChrome(tone: active ? .selected : .neutral))
        }.menuStyle(.borderlessButton).menuIndicator(.hidden)
            .accessibilityLabel("Teleprompter")
            .accessibilityIdentifier("workspace-teleprompter-selector")
    }

    @ViewBuilder private func menuItem(_ title: LocalizedStringKey, active: Bool) -> some View {
        if active { Label(title, systemImage: "checkmark") }
        else { Text(title) }
    }
}
struct TeleprompterPreviewButton: View {
    @ObservedObject private var controller = TeleprompterWindow.shared
    @State private var choosingPage = false
    var body: some View {
        Button { controller.togglePreview() } label: {
            Text(verbatim: "PRW")
                .font(.jarasSystem(size: TimelineEditingBarMetrics.labelSize, weight: .semibold))
                .foregroundStyle(controller.previewActive ? JarasTheme.green : JarasTheme.liveOffRed)
                .modifier(DesktopToolbarChrome(tone: controller.previewActive ? .live : .neutral))
                .accessibilityLabel("Preview")
        }.buttonStyle(.plain)
            .overlay(TeleprompterRightClick(action: { choosingPage = true }))
            .help(Text("Preview"))
            .popover(isPresented: $choosingPage) { TeleprompterPreviewSlotMenu(controller: controller) }
    }
}
private struct TeleprompterRightClick: NSViewRepresentable {
    let action: () -> Void
    func makeNSView(context: Context) -> TeleprompterRightClickView { TeleprompterRightClickView() }
    func updateNSView(_ view: TeleprompterRightClickView, context: Context) { view.action = action }
}
private final class TeleprompterRightClickView: RightClickTargetView { override var priority: Int { 100 } }

private struct TeleprompterProjectionView: View {
    @ObservedObject private var blockTextColor = AppearanceColor.shared("jaras.setlist.blockTextColor", default: 0x69ed91)
    @ObservedObject private var allRegionsTextColor = AppearanceColor.shared("jaras.setlist.allRegionsTextColor", default: 0xffffff)
    @ObservedObject private var playlistTextColor = AppearanceColor.shared("jaras.setlist.playlistTextColor", default: 0x00ff9a)
    @ObservedObject private var unifiedTextColor = AppearanceColor.shared("jaras.setlist.unifiedTextColor", default: 0xffeb3b)
    let index: Int
    @ObservedObject var display: TPProjectionDisplay
    @ObservedObject var preferences: TeleprompterPreferences
    @ObservedObject var video: VideoPlayback
    @ObservedObject private var notice = TPNoticeController.shared
    @ObservedObject private var timer = TeleprompterTimerController.shared
    @AppStorage("jaras.language") private var language = "en"
    private var content: DAWRemoteTeleprompter {
        let data = display.data, settings = preferences.settings
        let blocks = data.preview.map { block in
            DAWRemoteTeleprompter.Block(id: UUID(uuidString: block.id)!, name: block.name, color: block.color, rows: block.songs.map { song in
                .init(id: song.id, name: song.name, color: data.previewColor(song, in: block, settings: settings), duration: song.duration, liveExecuted: song.liveExecuted,
                    playing: data.previewPlayback.playingEntry == song.id, queued: data.previewPlayback.queuedEntry == song.id,
                    playbackProgress: data.previewPlayback.progress(for: song.id), followsSetlistColor: data.followsSetlistColor ? true : nil)
            }, nameColor: UInt32(blockTextColor.value), scrollsWithSetlist: data.scrollsWithSetlist ? true : nil)
        }
        return .init(index: index, text: data.text, chords: data.chords, song: data.song, queued: data.queued,
                     progress: data.progress, style: .init(), preview: display.previewActive, blocks: blocks, settings: settings, loopActive: data.loopActive, lyricScroll: data.lyricScroll)
    }
    var body: some View {
        TeleprompterNoticeStage(settings: preferences.settings, preview: display.previewActive,
            noticeActive: notice.active && (index == 1 ? notice.appearance.window1 : notice.appearance.window2)) {
                TeleprompterProjectionLayout(content: content, fullscreen: display.fullscreen,
                    timerValue: { (timer.displayText(spaced: true), timer.displayOpacity(), timer.expired()) },
                    media: { ProjectionMediaSurface(controller: video) })
            } notice: {
                TPNoticeOverlay(index: index)
            }.environment(\.locale, Locale(identifier: language))
    }
}
#else
@MainActor final class TeleprompterWindow: ObservableObject {
    static let shared = TeleprompterWindow()
    @Published var previewActive = false
    @Published private(set) var previewSlots = TeleprompterPreviewSlots.load()
    var previewPage: Int { previewSlots.selected }
    func togglePreview() { previewActive.toggle() }
    func selectPreviewPage(_ page: Int) {
        previewSlots.selected = min(TeleprompterPreviewSlots.slotCount - 1, max(0, page))
        previewSlots.follow = nil
        previewSlots.save()
    }
    func setPreviewFollow(_ follow: TeleprompterBlockFollow?) {
        previewSlots.follow = follow
        previewSlots.save()
    }
    func advancePreviewSlot(_ slot: Int) {
        previewSlots.advance(slot)
        previewSlots.save()
    }
    func invalidatePreview() {}
    func update(_ snapshot: ShowSnapshot,revision: UInt64 = 0) {
        TeleprompterTimerController.shared.observePlayback(snapshot)
        TPNoticeController.shared.observeTransport(playing: snapshot.transport.playing || snapshot.transport.subPlay.playing)
    }
}
#endif

struct TeleprompterPreviewSlotMenu: View {
    @ObservedObject var controller: TeleprompterWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Preview").font(.jarasHeadline)
            HStack(spacing: 4) {
                ForEach(0..<TeleprompterPreviewSlots.slotCount, id: \.self) { slot in
                    let selected = controller.previewSlots.follow == nil && controller.previewPage == slot
                    let button = Button { controller.selectPreviewPage(slot) } label: {
                        Text(verbatim: controller.previewSlots.label(slot))
                            .frame(maxWidth: .infinity).frame(height: 28)
                            .background(selected ? JarasTheme.display : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                    }
                    #if os(macOS)
                    button.buttonStyle(.plain)
                        .overlay(TeleprompterRightClick(action: { controller.advancePreviewSlot(slot) }))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    #else
                    button.buttonStyle(IpadTapHoldButtonStyle(hold: { controller.advancePreviewSlot(slot) }))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    #endif
                }
            }.padding(2).background(JarasTheme.panel, in: RoundedRectangle(cornerRadius: 6))
            ForEach(TeleprompterBlockFollow.allCases, id: \.self) { mode in
                Button {
                    controller.setPreviewFollow(controller.previewSlots.follow == mode ? nil : mode)
                } label: {
                    HStack {
                        Image(systemName: controller.previewSlots.follow == mode ? "checkmark.square.fill" : "square")
                        Text(LocalizedStringKey(mode.title))
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(controller.previewSlots.follow == mode ? .isSelected : [])
            }
        }.padding(16).frame(width: 430)
    }
}

#if os(macOS)
struct TPNoticeAppearance: Codable {
    var window1 = true, window2 = true, emojiEnabled = false, cleanDisplay = true
    var emoji = "⚠️", font = "Arial"
    var scale = 100.0
    var text: UInt32 = 0xffffff, background: UInt32 = 0x000000, flash: UInt32 = 0xffdc52
}
@MainActor final class TPNoticeEditorPresentation: ObservableObject {
    @Published fileprivate(set) var isOpen = false
}

@MainActor final class TPNoticeController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = TPNoticeController()
    @Published var appearance: TPNoticeAppearance { didSet { persist() } }
    @Published var templates: [String] { didSet { persist() } }
    @Published var images: [Data?] { didSet { persist() } }
    @Published var draft = ""
    @Published var slot = -1
    @Published private(set) var message = ""
    @Published private(set) var image: NSImage?
    @Published private(set) var pinned = false
    @Published private(set) var pinWhenStopped = false
    private(set) var stoppedNoticeActive = false
    private var playbackRunning = false
    private var stoppedText = ""
    private var stoppedSlot = -1
    func setPinWhenStopped(_ enabled: Bool, text: String? = nil, selectedSlot: Int? = nil) {
        pinWhenStopped = enabled
        if enabled {
            stoppedText = String((text ?? draft).prefix(500)); stoppedSlot = selectedSlot ?? slot
            if !playbackRunning { presentStoppedNotice() }
        } else if stoppedNoticeActive { clear() }
    }
    func observeTransport(playing: Bool) {
        guard playing != playbackRunning else { return }
        playbackRunning = playing
        if playing { if stoppedNoticeActive { clear() } }
        else if pinWhenStopped && !active { presentStoppedNotice() }
    }
    private func presentStoppedNotice() {
        let previousDraft = draft, previousSlot = slot
        draft = stoppedText; slot = stoppedSlot
        defer { draft = previousDraft; slot = previousSlot }
        if send() {
            stoppedNoticeActive = true; pinned = true
            schedule(seconds: 20)
        }
    }

    @Published private(set) var flashing = false
    private var flashTask: Task<Void, Never>?
    private(set) var remoteImage: String?
    @Published private(set) var sentAt = Date.distantPast
    @Published private(set) var deadline: Date?
    private var pausedRemaining = 20.0
    private var expiry: Task<Void, Never>?
    private var panel: NSWindow?
    let editorPresentation = TPNoticeEditorPresentation()
    private var globalDraft = ""
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appearance = defaults.data(forKey: "jaras.notices.appearance").flatMap { try? JSONDecoder().decode(TPNoticeAppearance.self, from: $0) } ?? TPNoticeAppearance()
        let stored = defaults.stringArray(forKey: "jaras.notices.templates") ?? []
        templates = (0..<3).map { stored.indices.contains($0) ? stored[$0] : "" }
        images = (0..<3).map { defaults.data(forKey: "jaras.notices.image.\($0)") }
        super.init()
    }
    private func persist() {
        if let data = try? JSONEncoder().encode(appearance) { defaults.set(data, forKey: "jaras.notices.appearance") }
        defaults.set(templates, forKey: "jaras.notices.templates")
        for i in 0..<3 { defaults.set(images[i], forKey: "jaras.notices.image.\(i)") }
    }
    func reload() {
        let appearance = defaults.data(forKey: "jaras.notices.appearance").flatMap { try? JSONDecoder().decode(TPNoticeAppearance.self, from: $0) } ?? self.appearance
        let stored = defaults.stringArray(forKey: "jaras.notices.templates") ?? self.templates
        let images = (0..<3).map { defaults.data(forKey: "jaras.notices.image.\($0)") }
        self.appearance = appearance
        self.templates = (0..<3).map { stored.indices.contains($0) ? stored[$0] : "" }
        self.images = images
        if slot >= 0 { draft = templates[slot] }
    }
    var active: Bool { !message.isEmpty || image != nil }
    func remaining(at date: Date = Date()) -> Double { pinned ? pausedRemaining : max(0, deadline?.timeIntervalSince(date) ?? 0) }
    func select(_ index: Int) {
        if slot == -1 { globalDraft = draft }
        slot = index; draft = index == -1 ? globalDraft : templates[index]
    }
    @discardableResult func send() -> Bool {
        let value = String(draft.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        let selectedImage = slot >= 0 ? images[slot].flatMap(NSImage.init(data:)) : nil
        guard !value.isEmpty || selectedImage != nil else { return false }
        if stoppedNoticeActive { pinned = false }
        stoppedNoticeActive = false
        message = value; image = selectedImage; sentAt = Date(); pausedRemaining = 20
        remoteImage = slot >= 0 ? images[slot].map { "data:image/jpeg;base64," + $0.base64EncodedString() } : nil
        flashing = true; flashTask?.cancel()
        flashTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_050_000_000) } catch { return }
            self?.flashing = false
        }
        schedule(seconds: 20)
        return true
    }
    private func schedule(seconds: Double) {
        expiry?.cancel(); deadline = pinned ? nil : Date().addingTimeInterval(seconds)
        guard !pinned else { return }
        expiry = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) } catch { return }
            self?.clear()
        }
    }
    func togglePin() {
        let seconds = active ? remaining() : 20
        pinned.toggle(); pausedRemaining = seconds
        if active { schedule(seconds: seconds) }
    }
    func clear() {
        let restore = active && !stoppedNoticeActive && pinWhenStopped && !playbackRunning
        stoppedNoticeActive = false
        expiry?.cancel(); expiry = nil
        flashTask?.cancel(); flashTask = nil
        if flashing { flashing = false }
        if !message.isEmpty { message = "" }
        if image != nil { image = nil }
        remoteImage = nil
        if deadline != nil { deadline = nil }
        if pinned { pinned = false }
        if restore { presentStoppedNotice() }
    }
    func chooseImage(for index: Int? = nil) {
        let imageSlot = index ?? slot
        guard images.indices.contains(imageSlot) else { return }
        let picker = NSOpenPanel(); picker.allowedContentTypes = [.image]; picker.allowsMultipleSelection = false
        picker.begin { [weak self] response in
            guard response == .OK, let url = picker.url, let source = NSImage(contentsOf: url), let self else { return }
            let ratio = min(1, 1920 / max(source.size.width, source.size.height))
            let resized = NSImage(size: NSSize(width: source.size.width * ratio, height: source.size.height * ratio))
            resized.lockFocus(); source.draw(in: NSRect(origin: .zero, size: resized.size)); resized.unlockFocus()
            if let data = resized.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data) {
                self.images[imageSlot] = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
            }
        }
    }
    func open() {
        if let panel {
            panel.title = JarasLocalization.string("Messages")
            panel.contentView?.isHidden = false
            ProjectionWindow.presentWorkspaceWindow(panel, activates: false)
            if !editorPresentation.isOpen { editorPresentation.isOpen = true }
            return
        }
        let window = NSPanel(contentRect: NSRect(x: 0,y: 0,width: 700,height: 430),styleMask: [.titled,.closable,.nonactivatingPanel],backing: .buffered,defer: false)
        window.becomesKeyOnlyIfNeeded = true
        ProjectionWindow.followWorkspaceWindow(window)
        window.title = JarasLocalization.string("Messages"); window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = NSSize(width: 660,height: 360)
        let host = NSHostingView(rootView: TPNoticeEditor(model: self).interfaceScaled())
        if #available(macOS 13, *) { host.sizingOptions = [] }
        window.contentView = host
        InterfaceScaling.shared.register(window)
        window.center(); ProjectionWindow.presentWorkspaceWindow(window, activates: false); panel = window
        editorPresentation.isOpen = true
    }
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        if !stoppedNoticeActive { clear() }
        DispatchQueue.main.async { [weak window] in
            if let window, !window.isVisible { window.contentView?.isHidden = true }
        }
        editorPresentation.isOpen = false
    }
}
// Keep SwiftUI's editor and its selection/focus intact; only make its native
// background transparent so the notice field stays visibly darker on macOS 12.
private struct NoticeEditorBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.refresh() }
    final class Surface: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
        func refresh() {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                var ancestor = self.superview
                while let container = ancestor {
                    if let editor = self.textEditor(in: container) {
                        editor.drawsBackground = false
                        editor.enclosingScrollView?.drawsBackground = false
                        editor.enclosingScrollView?.contentView.drawsBackground = false
                        return
                    }
                    ancestor = container.superview
                }
            }
        }
        private func textEditor(in view: NSView) -> NSTextView? {
            if let editor = view as? NSTextView { return editor }
            for child in view.subviews {
                if let editor = textEditor(in: child) { return editor }
            }
            return nil
        }
    }
}

private struct TPNoticeEditor: View {
    @AppStorage("jaras.language") private var language = "en"
    @ObservedObject var model: TPNoticeController
    @StateObject private var sendFeedback = NoticeSendFeedback()
    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Button {
                    let id = sendFeedback.begin()
                    sendFeedback.complete(id, result: model.send() ? .accepted : .rejected)
                } label: { NoticeSendButtonLabel(phase: sendFeedback.phase) }
                    .buttonStyle(NoticeSendButtonStyle(phase: sendFeedback.phase))
                    .keyboardShortcut(.return, modifiers: .command)
                Button("Withdraw message") { model.clear() }.disabled(!model.active)
                Toggle("Pin", isOn: Binding(get: { model.pinned },set: { _ in model.togglePin() })).toggleStyle(.button)
                Toggle(isOn: Binding(get: { model.pinWhenStopped }, set: { model.setPinWhenStopped($0) })) {
                    Text("Pin while transport is stopped").font(.jarasSystem(size: 12)).lineLimit(2).frame(maxWidth: 190)
                }.toggleStyle(.button)
                Spacer()
                TimelineView(.animation(minimumInterval: 0.25, paused: !model.active || model.pinned)) { context in Text("\(Int(ceil(model.remaining(at: context.date))))s").monospacedDigit() }
            }
            NoticeSendFeedbackView(feedback: sendFeedback)
            Picker("Message", selection: Binding(get: { model.slot },set: { model.select($0) })) {
                Text("Global").tag(-1)
                ForEach(0..<3) { index in Text("Message \(index + 1)").tag(index) }
            }.pickerStyle(.segmented)
            Group {
                if #available(macOS 13, *) {
                    TextEditor(text: $model.draft).scrollContentBackground(.hidden)
                } else {
                    TextEditor(text: $model.draft).background(NoticeEditorBackground())
                }
            }.font(.jarasSystem(size: 18))
                .padding(8).background(Color(hex: 0x101010))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.14), lineWidth: 1).allowsHitTesting(false))
                .onChange(of: model.draft) { value in
                    if value.count > 500 { model.draft = String(value.prefix(500)) }
                }
            HStack {
                Text("\(model.draft.count) / 500").foregroundStyle(.secondary)
                Spacer()
                if model.slot >= 0 {
                    Button("Save") { model.templates[model.slot] = model.draft }
                    Button("Add image") { model.chooseImage() }
                    if model.images[model.slot] != nil { Button("Remove image") { model.images[model.slot] = nil } }
                }
            }
        }.padding(16).background(JarasTheme.panel).foregroundStyle(JarasTheme.text).environment(\.locale, Locale(identifier: language))
            .onDisappear { sendFeedback.reset() }
    }
}
private struct TPNoticeOverlay: View {
    @ObservedObject var model: TPNoticeController = .shared
    let index: Int
    var body: some View {
        if model.active && (index == 1 ? model.appearance.window1 : model.appearance.window2) {
            TimelineView(.animation(minimumInterval: 0.175, paused: !model.flashing)) { context in
                GeometryReader { geometry in
                    let appearance = model.appearance
                    let elapsed = context.date.timeIntervalSince(model.sentAt)
                    let flash = model.flashing && elapsed < 1.05 && Int(max(0, elapsed) / 0.175) % 2 == 0
                    VStack {
                        if let image = model.image { Image(nsImage: image).resizable().scaledToFit() }
                        else {
                            let text = model.message.uppercased()
                            Text(appearance.emojiEnabled ? "\(appearance.emoji) \(text) \(appearance.emoji)" : text)
                                .font(tpNoticeFont(appearance.font,size: min(72,max(24,geometry.size.width * 0.078)) * appearance.scale / 100))
                                .foregroundStyle(Color(hex: appearance.text)).multilineTextAlignment(.center).minimumScaleFactor(0.3)
                        }
                    }.padding(24).frame(width: geometry.size.width, height: geometry.size.height, alignment: .center)
                        .background(Color(hex: flash ? appearance.flash : appearance.background))
                        .clipped()
                }
            }.allowsHitTesting(false)
        }
    }
}
#endif

struct TPNoticeSettingsView: View {
    @ObservedObject private var model = TPNoticeController.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Show on TP-1", isOn: $model.appearance.window1)
            Toggle("Show on TP-2", isOn: $model.appearance.window2)
            Picker("Font", selection: $model.appearance.font) {
                ForEach(Array(Set(["Arial","Segoe UI","Verdana","Tahoma","Georgia","Trebuchet MS","Menlo","Impact",model.appearance.font])).sorted(), id: \.self) { Text($0).tag($0) }
            }
            Text("Text scale: \(Int(model.appearance.scale))%")
            Slider(value: $model.appearance.scale, in: 50...100)
            color("Text color", path: \.text); color("Background color", path: \.background); color("Flash color", path: \.flash)
            Toggle("Show emoji", isOn: $model.appearance.emojiEnabled)
            TextField("Emoji", text: $model.appearance.emoji).onChange(of: model.appearance.emoji) { value in
                if value.count > 8 { model.appearance.emoji = String(value.prefix(8)) }
            }
        }.padding(16)
    }
    private func color(_ label: String, path: WritableKeyPath<TPNoticeAppearance, UInt32>) -> some View {
        ColorPicker(LocalizedStringKey(label), selection: Binding(get: { Color(hex: model.appearance[keyPath: path]) }, set: { value in
            #if os(macOS)
            if let rgb = NSColor(value).usingColorSpace(.deviceRGB) { model.appearance[keyPath: path] = UInt32((rgb.redComponent * 255).rounded()) << 16 | UInt32((rgb.greenComponent * 255).rounded()) << 8 | UInt32((rgb.blueComponent * 255).rounded()) }
            #else
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            if UIColor(value).getRed(&r, green: &g, blue: &b, alpha: &a) { model.appearance[keyPath: path] = UInt32((r * 255).rounded()) << 16 | UInt32((g * 255).rounded()) << 8 | UInt32((b * 255).rounded()) }
            #endif
        }), supportsOpacity: false)
    }
}
