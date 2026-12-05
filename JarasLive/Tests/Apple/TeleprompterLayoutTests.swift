
struct LiveTeleprompterSettingsFixture: View {
    @ObservedObject var preferences: TeleprompterPreferences
    var body: some View {
        TeleprompterProjectionLayout(content: .init(index: 1, text: "Atualização ao vivo", chords: "", song: "", queued: "", progress: 0,
                                                    style: .init(), settings: preferences.settings), fullscreen: false,
                                    timerValue: { ("00 : 00 : 10", 1, false) }, media: { EmptyView() })
    }
}
// Exercise the actual SwiftUI projection, rather than only asserting that a
// preference stores a value. Each exposed setting must change rendered pixels
// in the content mode to which it belongs, for both projection indices.
MainActor.assumeIsolated {
    _ = NSApplication.shared
    func fixture(_ settings: TeleprompterSettings, index: Int = 1, preview: Bool = false) -> DAWRemoteTeleprompter {
        .init(index: index, text: "Minha letra\nSegunda linha", chords: "Cm / G7", song: "Minha música", queued: "Na fila",
              progress: 0.42, style: .init(), preview: preview,
              blocks: [.init(id: UUID(), name: "Repertório", color: 0x4488ff,
                             rows: [.init(id: UUID(), name: "Primeira música",
                                          color: settings.previewNameColor(region: 0x44ff88, setlist: 0xffffff), duration: 123),
                                    .init(id: UUID(), name: "Segunda música",
                                          color: settings.previewNameColor(region: 0xff4488, setlist: 0xffffff), duration: 234)])], settings: settings,
              lyricScroll: .init(id: UUID(), duration: 6, elapsed: 3, playing: false))
    }
    func pixels(_ content: DAWRemoteTeleprompter, expired: Bool = false,
                size: CGSize = CGSize(width: 800, height: 600), inspect: (NSBitmapImageRep) -> Void = { _ in }) -> Data {
        let view = NSHostingView(rootView: TeleprompterProjectionLayout(content: content, fullscreen: false,
            timerValue: { ("00 : 12 : 34", 1, expired) }, media: {
                // Nonuniform media makes the actual scale transform observable.
                HStack(spacing: 0) { Color.blue; Color.red; Color.green }.frame(width: 300, height: 200)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        view.layoutSubtreeIfNeeded()
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        inspect(bitmap)
        let data = Data(bytes: bitmap.bitmapData!, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        window.orderOut(nil); window.contentView = nil; window.close()
        return data
    }
    // Media owns the entire viewport, regardless of decorations or fullscreen.
    for fullscreen in [false, true] {
        for clear in [false, true] {
            for scale in [50.0, 100.0, 150.0] {
                var settings = TeleprompterSettings()
                settings.clearMode = clear; settings.mediaScale = scale; settings.windowBorderEnabled = false
                let view = NSHostingView(rootView: TeleprompterProjectionLayout(
                    content: .init(index: 1, text: "", chords: "", song: "", queued: "", progress: 0, style: .init(), settings: settings),
                    fullscreen: fullscreen, timerValue: { ("", 1, false) }, media: { Color.red }))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.contentView = view; window.orderFrontRegardless()
                RunLoop.main.run(until: Date().addingTimeInterval(0.04)); view.layoutSubtreeIfNeeded()
                let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let edge = bitmap.colorAt(x: 2, y: 2)!.usingColorSpace(.sRGB)!
                precondition((edge.redComponent > 0.5) == (scale >= 100), "Media scale must use full viewport including top edge")
                window.orderOut(nil); window.contentView = nil; window.close()
            }
        }
    }
    var coloredSettings = TeleprompterSettings()
    // During the slow scroll the upcoming lyric enters before the cue changes.
    var scrollSettings = TeleprompterSettings()
    scrollSettings.lyricsDisplayMode = "verticalScroll"
    scrollSettings.progressEnabled = false
    var scroll = fixture(scrollSettings)
    let cueID = UUID()
    scroll.lyricScroll = .init(id: cueID, duration: 10, elapsed: 9.5, playing: false)
    let withoutNext = pixels(scroll)
    scroll.lyricScroll = .init(id: cueID, duration: 10, elapsed: 9.5, playing: false, nextText: "PRÓXIMA ESTROFE")
    precondition(pixels(scroll) != withoutNext, "The next lyric must already be visible before the item ends")
    scrollSettings.lyricsDisplayMode = "pageChange"
    scroll.settings = scrollSettings
    let pageWithNext = pixels(scroll)
    scroll.lyricScroll = .init(id: cueID, duration: 10, elapsed: 9.5, playing: false)
    precondition(pixels(scroll) == pageWithNext, "Page change keeps one lyric on screen")
    // Loop status always occupies the footer, even with progress disabled or at the top.
    var loopSettings = TeleprompterSettings()
    loopSettings.rgbWindowBorderEnabled = false
    var loopContent = fixture(loopSettings)
    let withoutLoop = pixels(loopContent)
    loopContent.loopActive = true
    let withLoop = pixels(loopContent)
    precondition(withLoop != withoutLoop, "Active loop must change the projection when progress is disabled")
    for position in ["top", "bottom"] {
        loopSettings.progressEnabled = true; loopSettings.progressPosition = position
        loopContent.settings = loopSettings
        precondition(pixels(loopContent) == withLoop, "Loop footer replaces progress regardless of its configured position")
    }
    loopContent.loopActive = false
    precondition(pixels(loopContent) != withLoop, "Releasing the loop must restore normal progress")
    coloredSettings.clockEnabled = false; coloredSettings.localClockEnabled = false
    coloredSettings.songNameEnabled = false; coloredSettings.queueNameEnabled = false
    coloredSettings.windowBorderEnabled = false; coloredSettings.textBoxEnabled = false
    coloredSettings.chordsEnabled = false; coloredSettings.textColor = 0xffffff
    var colored = DAWRemoteTeleprompter(index: 1, text: "Am Palavra", chords: "", song: "", queued: "", progress: 0, style: .init(), settings: coloredSettings)
    let unstyledPixels = pixels(colored)
    colored.textStyled = ItemTextColors.encode([.init(text: "Am", color: 0xff4040), .init(text: " Palavra")])
    precondition(pixels(colored) != unstyledPixels, "Selected lyric colour must change the actual projection pixels")
    colored.textStyled = nil; colored.chords = "Am G"; coloredSettings.chordsEnabled = true; colored.settings = coloredSettings
    let defaultChords = pixels(colored)
    colored.chordsStyled = ItemTextColors.encode([.init(text: "Am", color: 0x54ef86), .init(text: " G")])
    precondition(pixels(colored) != defaultChords, "Selected chord colour must change the actual projection pixels")
    var spacious = TeleprompterSettings()
    spacious.clockEnabled = false; spacious.localClockEnabled = false
    spacious.songNameEnabled = false; spacious.queueNameEnabled = false
    spacious.progressEnabled = false; spacious.windowBorderEnabled = false
    spacious.textBoxEnabled = false; spacious.textColor = 0xffffff
    spacious.chordsEnabled = true; spacious.chordColor = 0x0000ff
    func lyricFixture(_ settings: TeleprompterSettings, chords: String) -> DAWRemoteTeleprompter {
        .init(index: 1, text: "A\nA\nA\nA", chords: chords, song: "", queued: "", progress: 0,
              style: .init(), settings: settings)
    }
    func whitePixels(_ bytes: Data) -> Int {
        let data = Array(bytes)
        return stride(from: 0, to: data.count - 3, by: 4).reduce(0) { total, i in
            total + (data[i] > 240 && data[i+1] > 240 && data[i+2] > 240 ? 1 : 0)
        }
    }
    let withChords = whitePixels(pixels(lyricFixture(spacious, chords: "Cm")))
    let emptyChords = whitePixels(pixels(lyricFixture(spacious, chords: "")))
    spacious.chordsEnabled = false
    let hiddenChords = whitePixels(pixels(lyricFixture(spacious, chords: "Cm")))
    precondition(emptyChords > withChords && hiddenChords == emptyChords,
                 "Hidden or absent chords must return their height to the lyric area and typography")
    spacious.clockColor = 0x0000ff; spacious.localClockColor = 0x0000ff
    spacious.songNameColor = 0x0000ff; spacious.queueNameColor = 0x0000ff; spacious.progressColor = 0x0000ff
    spacious.clockBorderEnabled = false; spacious.localClockBorderEnabled = false
    func fullFixture(_ settings: TeleprompterSettings) -> DAWRemoteTeleprompter {
        .init(index: 1, text: "A\nA\nA\nA", chords: "", song: "Song", queued: "Next", progress: 0.5,
              style: .init(), settings: settings)
    }
    let allHidden = whitePixels(pixels(fullFixture(spacious)))
    for field in [\TeleprompterSettings.clockEnabled, \.localClockEnabled, \.songNameEnabled, \.queueNameEnabled, \.progressEnabled] {
        var visible = spacious; visible[keyPath: field] = true
        precondition(allHidden > whitePixels(pixels(fullFixture(visible))),
                     "Every hidden decoration must release its height to the lyrics")
    }
    var base = TeleprompterSettings()
    base.songNameEnabled = true; base.progressEnabled = true
    do {
        var settings = base
        settings.clockEnabled = false; settings.localClockEnabled = false
        settings.showsLyricsWithPreview = true
        for size in [CGSize(width: 800, height: 400), CGSize(width: 400, height: 800)] {
            let portrait = size.height > size.width
            let original = fixture(settings, preview: true)
            var width = 0, height = 0, stride = 0, bytesPerPixel = 0
            let reference = pixels(original, size: size) { bitmap in
                width = bitmap.pixelsWide; height = bitmap.pixelsHigh
                stride = bitmap.bytesPerRow; bytesPerPixel = bitmap.bitsPerPixel / 8
            }
            func changedHalves(_ candidate: Data) -> [Int] {
                precondition(reference.count == candidate.count)
                var counts = [0, 0]
                for y in 0..<height {
                    for x in 0..<width {
                        let i = y * stride + x * bytesPerPixel
                        if reference[i] != candidate[i] || reference[i + 1] != candidate[i + 1] || reference[i + 2] != candidate[i + 2] {
                            counts[portrait ? 2 * y / height : 2 * x / width] += 1
                        }
                    }
                }
                return counts
            }
            var lyricSettings = settings
            lyricSettings.textColor = 0xff00ff
            var lyric = original
            lyric.settings = lyricSettings
            let lyricChanges = changedHalves(pixels(lyric, size: size))
            precondition(lyricChanges[0] > 0 && lyricChanges[1] == 0, "Lyrics must use the leading half at \(size): \(lyricChanges)")
            var preview = original
            preview.blocks[0].rows[0].color = 0xffffff
            let previewChanges = changedHalves(pixels(preview, size: size))
            precondition(previewChanges[0] == 0 && previewChanges[1] > 0, "Preview must use the trailing half at \(size): \(previewChanges)")
        }
    }
    base.textCase = "original"
    for index in 1...2 {
        var content = fixture(base, index: index, preview: true)
        let plain = pixels(content)
        content.blocks[0].rows[0].liveExecuted = true
        precondition(pixels(content) != plain, "TP Live strike/red must change actual rendered text")
        content.blocks[0].rows[0].liveExecuted = false
        precondition(pixels(content) == plain, "Clearing Live restores the original preview")
        content.blocks[0].rows[0].playing = true
        content.blocks[0].rows[0].playbackProgress = 0.25
        let active = pixels(content)
        precondition(active != plain, "Playing preview needs a visible background/progress")
        content.blocks[0].rows[0].playbackProgress = 0.75
        precondition(pixels(content) != active, "Preview progress advances while song identity is unchanged")
        content.blocks[0].rows[0].playing = false
        content.blocks[0].rows[0].queued = true
        content.blocks[0].rows[0].playbackProgress = 0.25
        precondition(pixels(content) != active, "Queued song has a yellow background, distinct from playing red")
    }
    for position in ["left-top", "right-top", "left-bottom", "right-bottom"] {
        var paired = base; paired.clockPosition = position; paired.localClockPosition = "left"
        let original = pixels(fixture(paired))
        paired.localClockPosition = "right"
        precondition(pixels(fixture(paired)) == original, "Side clocks always occupy opposite halves")
        paired.localClockScale = 25
        precondition(pixels(fixture(paired)) == original, "Paired local clock follows timer scale")
        paired.clockScale = 60
        precondition(pixels(fixture(paired)) != original, "Timer scale changes the paired clocks")
    }
    do {
        var settings = base
        settings.songNameEnabled = true; settings.queueNameEnabled = true; settings.progressEnabled = true
        let visible = pixels(fixture(settings, preview: true))
        settings.songNameEnabled = false; settings.queueNameEnabled = false; settings.progressEnabled = false
        precondition(pixels(fixture(settings, preview: true)) == visible, "Preview ignores titles and the global progress bar")
        settings.isClear = true
        precondition(pixels(fixture(settings, preview: true)) == visible, "Preview stays opaque and suppresses media even with Clear enabled")
        settings = base; settings.localClockEnabled = false; settings.clockPosition = "left-top"
        let soloTimer = pixels(fixture(settings))
        settings.clockPosition = "right-top"
        precondition(pixels(fixture(settings)) == soloTimer, "A lone timer is always centered")
        settings.clockEnabled = false; settings.localClockEnabled = true; settings.localClockPosition = "left"
        let soloLocal = pixels(fixture(settings))
        settings.localClockPosition = "right"
        precondition(pixels(fixture(settings)) == soloLocal, "A lone local clock is always centered")
    }
    var checked = 0
    for index in 1...2 {
        for field in TPSettingField.all {
            var before = base
            if field.id == "previewRegionColor" { before.previewColorMode = "user" }
            var after = before
            let preview = field.id.hasPrefix("preview") || field.id == "ignorePreview"
            let expired = field.id == "clockExpiredColor"
            // These two settings act on the decoder/content selection, not on
            // typography; their integration is covered in the media/protocol tests.
            if field.id == "mediaStretch" || field.id == "progressMode" { continue }
            switch field {
            case .color(_, _, let path): after[keyPath: path] = 0x9c27ff
            case .range(_, _, let path, let limits): after[keyPath: path] = limits.lowerBound
            case .choice(_, _, let path, let options): after[keyPath: path] = options.last { $0.value != before[keyPath: path] }!.value
            case .toggle(_, _, let path): after[keyPath: path].toggle()
            }
            if field.id == "textCase" { after.textCase = "uppercase" }
            if field.id == "localClockPosition" { after.localClockPosition = "left" }
            if field.id == "previewRegionColorSource" { after.previewColorMode = "setlist" }
            precondition(pixels(fixture(before, index: index, preview: preview), expired: expired) != pixels(fixture(after, index: index, preview: preview), expired: expired),
                         "TP-\(index): \(field.id) must change the real display")
            checked += 1
        }
        for edge in ["left", "right"] {
            base.clockPosition = "center-top"
            var next = base; next.localClockPosition = edge == "left" ? "right" : "left"
            base.localClockPosition = edge
            precondition(pixels(fixture(base, index: index)) != pixels(fixture(next, index: index)), "the central timer preserves the local-clock edge preference")
        }
        for field in TPSettingField.all {
            guard case .choice(_, _, let path, let options) = field, field.id.hasSuffix("FontFamily") || field.id == "fontFamily" else { continue }
            let preview = field.id == "previewFontFamily"
            var defaults = base; defaults[keyPath: path] = "system"
            let original = pixels(fixture(defaults, index: index, preview: preview))
            for option in options where option.value != "system" {
                var selected = defaults; selected[keyPath: path] = option.value
                precondition(pixels(fixture(selected, index: index, preview: preview)) != original, "\(field.id): \(option.value) must use a font distinct from Default")
                checked += 1
            }
        }
        var ignored = base; ignored.ignoresPreview = true
        precondition(pixels(fixture(ignored, index: index, preview: true)) == pixels(fixture(ignored, index: index, preview: false)), "Ignore Preview must preserve normal lyrics, chords and media")
        var clear = base; clear.isClear = true
        var scaledClear = clear; scaledClear.mediaScale = 50
        precondition(pixels(fixture(clear, index: index)) != pixels(fixture(scaledClear, index: index)), "media scale also works in media-only mode")
    }
    for size in [CGSize(width: 800, height: 400), CGSize(width: 400, height: 800)] {
        var settings = TeleprompterSettings(); settings.clockEnabled = false; settings.localClockEnabled = false
        settings.songNameEnabled = false; settings.queueNameEnabled = false; settings.chordsEnabled = false
        settings.windowBorderEnabled = false; settings.textBoxColor = 0x808080
        let encoded = ItemTextColors.encodeColumns([
            ItemTextColors.encode([.init(text: "FIRST", color: 0xff4040)]),
            ItemTextColors.encode([.init(text: "SECOND", color: 0x54ef86)])])
        var content = fixture(settings); content.text = ItemTextColors.plain(encoded); content.textStyled = encoded
        let host = NSHostingView(rootView: TeleprompterProjectionLayout(content: content, fullscreen: false, timerValue: { ("", 1, false) }, media: { EmptyView() }))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08)); host.layoutSubtreeIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        var redX = 0.0, redY = 0.0, greenX = 0.0, greenY = 0.0, redCount = 0.0, greenCount = 0.0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.redComponent > 0.65 && color.redComponent > color.greenComponent * 1.5 { redX += Double(x); redY += Double(y); redCount += 1 }
                if color.greenComponent > 0.6 && color.greenComponent > color.redComponent * 1.3 { greenX += Double(x); greenY += Double(y); greenCount += 1 }
            }
        }
        if let png = bitmap.representation(using: .png, properties: [:]) { try! png.write(to: URL(fileURLWithPath: "/tmp/catlive124-columns-\(Int(size.width)).png")) }
        precondition(redCount > 20 && greenCount > 20, "Both independently colored columns must be visible")
        if size.width > size.height { precondition(redX/redCount < greenX/greenCount, "Landscape orders columns left to right") }
        else { precondition(redY/redCount < greenY/greenCount, "Portrait orders columns top to bottom") }
        window.orderOut(nil); window.contentView = nil; window.close()
    }
    let suite = "catlive-tp-live-test-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = TeleprompterPreferences(defaults: defaults), second = TeleprompterPreferences(defaults: defaults, key: "tp2")
    let live = NSHostingView(rootView: LiveTeleprompterSettingsFixture(preferences: first))
    let liveWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
    liveWindow.isReleasedWhenClosed = false; liveWindow.contentView = live; liveWindow.orderFrontRegardless()
    func livePixels() -> Data {
        RunLoop.main.run(until: Date().addingTimeInterval(0.04)); live.layoutSubtreeIfNeeded()
        let bitmap = live.bitmapImageRepForCachingDisplay(in: live.bounds)!
        live.cacheDisplay(in: live.bounds, to: bitmap)
        return Data(bytes: bitmap.bitmapData!, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    }
    var displayed = livePixels()
    first.set(\.textScale, 45)
    var updated = livePixels(); precondition(updated != displayed, "scale changes an already-open projection without replacing its host")
    displayed = updated; first.set(\.textColor, 0xff0000)
    updated = livePixels(); precondition(updated != displayed, "color changes an already-open projection")
    displayed = updated; first.set(\.fontFamily, "mono")
    updated = livePixels(); precondition(updated != displayed, "font changes an already-open projection")
    liveWindow.orderOut(nil); liveWindow.contentView = nil; liveWindow.close()
    first.set(\.textScale, 45); second.set(\.clockScale, 135)
    first.select(.day); first.set(\.textScale, 80); first.select(.night)
    precondition(first.settings.textScale == 45 && second.settings.textScale == 100, "independent windows and presets")
    let reopened = TeleprompterPreferences(defaults: defaults)
    precondition(reopened.settings.textScale == 45 && reopened.selected == .night, "appearance survives reopening")
    reopened.select(.day); precondition(reopened.settings.textScale == 80, "day appearance survives reopening")
    print("PASS: \(checked) rendered TP setting checks, central and paired clocks, clear-media scale, live updates, independent windows/presets and persistence")
}
