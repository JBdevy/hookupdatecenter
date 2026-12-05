setbuf(stdout,nil)
// This independent reference verifies palette, geometry and text composition.
extension NativeTimelineHeaderView {
    func arrangementInkForTest() -> (CGRect?, CGRect?) {
        let band = sectionSpanLayer.sublayers?.first as? CAShapeLayer
        let fill = band?.path
        if let fill {
            precondition(!fill.contains(fill.boundingBox.origin), "the band rounds the real leading corner")
            precondition(band?.fillColor?.alpha == 1, "the full Part band uses the opaque marker color")
        }
        let endLine = sectionEndLayer.sublayers?.first as? CAShapeLayer
        precondition(endLine != nil && endLine?.lineDashPattern == nil, "the end of a Part is a solid line")
        return (fill?.boundingBox, endLine?.path?.boundingBox)
    }

    func drawOriginalForTest(in context: CGContext) {
        guard configuration != nil else { return }
        context.saveGState(); defer { context.restoreGState() }
        context.translateBy(x: -tile.minX, y: 0)
        for region in regions {
            let part = region.part
            let rect = CGRect(x: part.startTime * scale, y: CGFloat(region.lane) * 24,
                width: max(1, (part.endTime - part.startTime) * scale), height: 24)
            guard rect.intersects(tile) else { continue }
            var fill = rect; fill.size.height -= 1
            context.setFillColor(region.fill)
            if fill.width >= 5 {
                context.addPath(CGPath(roundedRect: fill, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
                context.fillPath()
            } else { context.fill(fill) }
            // The label follows the visible region; the right identifier appears
            // only when its real edge and enough space for both labels are visible.
            let left = max(rect.minX, viewport.minX)
            let right = min(rect.maxX, viewport.maxX)
            var nameEnd = right
            if rect.maxX <= viewport.maxX,
               let identifier = TimelineStaticText.label(region.identifier, style: .regionIdentifier, displayScale: displayScale),
               right - left >= identifier.width + 26 {
                let y = ((rect.midY - identifier.size.height / 2) * identifier.rasterScale).rounded() / identifier.rasterScale
                NativeTimelineHeaderText.draw(identifier.image, size: identifier.size,
                    at: CGPoint(x: rect.maxX - 5 - identifier.width, y: y), in: context)
                nameEnd -= identifier.width + 8
            }
            drawName(region.name, rect: CGRect(x: left, y: rect.minY, width: max(0, nameEnd - left), height: rect.height),
                color: 0, centered: false, fontSize: 12, context: context)
        }
        if let bands = configuration?.bands {
            for part in sectionSpans {
                context.setFillColor(NativeTimelineHeaderColors.color(part.color))
                let rect = CGRect(x: part.start * scale, y: bands.partsTop + 1,
                    width: (part.end - part.start) * scale, height: bands.normalMarkerTop - bands.partsTop - 2)
                if rect.width >= 5 {
                    context.addPath(CGPath(roundedRect: rect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil))
                    context.fillPath()
                } else {
                    context.fill(rect)
                }
            }
        }
        for item in projectedMarkers {
            let x = (floor(item.marker.position * scale * displayScale) + 0.5) / displayScale
            if x >= tile.minX - 1, x <= tile.maxX + 1 {
                context.saveGState()
                context.setStrokeColor(item.colors.stem)
                context.setLineWidth(0.5 / displayScale); context.setLineDash(phase: 0, lengths: item.tempo ? [2, 3] : [])
                context.move(to: CGPoint(x: x, y: item.top + (item.parts ? 24 : 16)))
                context.addLine(to: CGPoint(x: x, y: tile.height)); context.strokePath()
                context.restoreGState()
            }
            guard item.rect.intersects(tile) else { continue }
            let rect = item.rect
            if item.tempo {
                let path = CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 4, cornerHeight: 4, transform: nil)
                context.addPath(path); context.setFillColor(displayColor); context.fillPath()
                context.addPath(path); context.setStrokeColor(lineColor); context.setLineWidth(1); context.strokePath()
            } else if !item.parts || sectionEndPositions[item.marker.id] == nil {
                context.setFillColor(item.colors.fill)
                if item.marker.sourceRegionID != nil || item.marker.unifiedRegionID != nil {
                    let path = CGPath(roundedRect: rect.insetBy(dx: 0.6, dy: 0.6), cornerWidth: 3, cornerHeight: 3, transform: nil)
                    context.addPath(path); context.fillPath()
                    context.addPath(path); context.setStrokeColor(linkedOutlineColor); context.setLineWidth(1.2); context.strokePath()
                } else { context.fill(rect) }
            }
            drawName(item.label, rect: rect, color: item.tempo ? 0xffffff : 0, centered: item.tempo,
                fontSize: item.parts ? 12 : 9, context: context)
        }
        // These boundaries previously overlaid the entire pinned header/body.
        for region in regions {
            let left = region.part.startTime * scale, right = region.part.endTime * scale
            guard right >= tile.minX - 6, left <= tile.maxX + 6 else { continue }
            let top = CGFloat(region.lane + 1) * 24
            context.saveGState()
            let path = CGMutablePath()
            for edge in [left, right] {
                let x = (floor(edge * displayScale) + 0.5) / displayScale
                path.move(to: CGPoint(x: x, y: top)); path.addLine(to: CGPoint(x: x, y: tile.height))
            }
            context.addPath(path); context.setLineWidth(0.5 / displayScale)
            context.setStrokeColor(region.fill); context.strokePath()
            context.restoreGState()
        }
        if let top = configuration.map({ $0.bands.partsTop + 3.5 }), tile.height > top {
            for end in sectionSpans where end.end * scale > tile.minX && end.end * scale <= tile.maxX {
                let x = max(tile.minX, end.start * scale, (floor(end.end * scale * displayScale) - 0.5) / displayScale)
                context.saveGState()
                context.setStrokeColor(NativeTimelineHeaderColors.color(end.color, alpha: 0.85))
                context.setLineWidth(0.5 / displayScale)
                context.move(to: CGPoint(x: x, y: top))
                context.addLine(to: CGPoint(x: x, y: tile.height)); context.strokePath()
                context.restoreGState()
            }
        }
    }
    private func drawName(_ name: String, rect: CGRect, color: UInt32, centered: Bool, fontSize: CGFloat, context: CGContext) {
        let available = rect.width - 8
        guard available >= 10, rect.intersects(tile) else { return }
        let measure: (String) -> CGFloat = { NativeTimelineHeaderText.label($0, color: color, scale: self.displayScale, fontSize: fontSize)?.width ?? 0 }
        let metrics = TimelineNameMetrics.metrics(name, fontSize: fontSize, measure: measure)
        guard centered || rect.minX + 4 + min(available, metrics.fullWidth) >= tile.minX,
              let displayed = metrics.fitting(name, width: available, measure: measure),
              let label = NativeTimelineHeaderText.label(displayed, color: color, scale: displayScale, fontSize: fontSize) else { return }
        context.saveGState()
        context.addPath(CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)); context.clip()
        let y = rect.midY - label.size.height / 2
        let point = CGPoint(x: centered ? rect.midX - label.width / 2 - 1 : rect.minX + 3,
                            y: centered ? y : (y * label.rasterScale).rounded() / label.rasterScale)
        NativeTimelineHeaderText.draw(label.image, size: label.size, at: point, in: context)
        context.restoreGState()
    }
}

@MainActor private func runNativeHeaderTests() {
    // Each cached entry uses exactly the previous conversion/color space,
    // including the distinct opaque-fill and withAlphaComponent(1) paths.
    let colorAlphas: [CGFloat?] = [nil, 0.14, 0.30, 0.45, 1]
    for hex in [UInt32(0), 0xffffff, 0x705264, 0x885965, 0x40a050, 0x999999] {
        for alpha in colorAlphas {
            let base = NSColor(Color(hex: hex))
            let original = (alpha.map { base.withAlphaComponent($0) } ?? base).cgColor
            let cached = NativeTimelineHeaderColors.color(hex, alpha: alpha)
            precondition(cached == original && cached.colorSpace == original.colorSpace && cached.components == original.components,
                "cached header colors must preserve the exact original components and color space")
            precondition(cached === NativeTimelineHeaderColors.color(hex, alpha: alpha),
                "repeated drawing colors retain the same CGColor object")
        }
    }
    let region = Part(id: UUID(), name: "Verso áÉção", startTime: 10, endTime: 30, color: 0x705264)
    let parent = Part(id: UUID(), name: "Special", startTime: 40, endTime: 55, color: 0x885965)
    let child = Part(id: UUID(), name: "Child", startTime: 40, endTime: 48, parentRegionID: parent.id)
    let ordinary = TimelineMarker(id: UUID(), name: "Bridge", position: 6, color: 0x40a050)
    let tied = TimelineMarker(id: UUID(), name: "Tied", position: 6, color: 0x4080c0)
    let section = TimelineMarker(id: UUID(), name: "Chorus", position: 14, color: 0xff9030, section: true)
    let linked = TimelineMarker(id: UUID(), name: "Source", position: 23, color: 0xb080e0, sourceRegionID: region.id)
    let tempo = TimelineMarker(id: UUID(), name: "TEMPO", position: 34, color: 0x999999, tempoBPM: 128, tempoBeats: 3, tempoUnit: 4)
    var song = Song(id: UUID(), name: "Header", duration: 100, bpm: 120, tracks: [],
        parts: [region, parent, child], markers: [ordinary, tied, section, linked, tempo])
    let window = NSWindow(contentRect: NSRect(x: -10000, y: 0, width: 700, height: 240),
        styleMask: .borderless, backing: .buffered, defer: false)
    let host = NSView(frame: CGRect(x: 0, y: 0, width: 100_000, height: 240))
    window.contentView = host
    let header = NativeTimelineHeaderView(); host.addSubview(header)
    var edits: [UUID] = [], deletes: [UUID] = [], seeks: [UUID] = [], moved: [TimelineMarker] = []
    func configuration() -> NativeTimelineHeaderConfiguration {
        let lanes = RegionLanes(parts: song.parts)
        let targets = song.parts.filter { $0.parentRegionID == nil }.map {
            NativeTimelineRegionTarget(id: $0.id, start: $0.startTime, end: $0.endTime,
                lane: lanes.lanes[$0.id] ?? 0, edgePadding: $0.id == parent.id ? 0 : 10,
                selected: $0.id == region.id, pinned: false, input: RegionRightClick(edit: {}))
        }
        return .init(song: song, lanes: lanes, rulerSections: song.tempoSections(until: song.timelineScrollEnd), parentIDs: [parent.id], regionTargets: targets,
            edit: { edits.append($0.id) }, rename: { _, _, _ in }, delete: { deletes.append($0) }, confirmDelete: { deletes.append($0) },
            seek: { seeks.append($0.id) }, move: { moved.append($0) })
    }
    header.configure(configuration())
    let viewport = CGRect(x: 0, y: 0, width: 700, height: 240)
    header.project(scale: 10, viewport: viewport, layoutWidth: 100_000, displayScale: 2)
    precondition(header.identifiersForTest == ["0st  01", JarasLocalization.string("Special")])
    precondition(header.colorsForTest == [0x705264, 0x885965])
    let labels = Dictionary(uniqueKeysWithValues: header.markersForTest.map { ($0.0, $0.2) })
    precondition(labels[section.id] == "CHORUS" && labels[linked.id] == "0st  VERSO ÁÉÇÃO" && labels[tempo.id] == "128  3/4",
        "section casing, source pitch and tempo formatting remain model-defined")
    let flags = Dictionary(uniqueKeysWithValues: header.markersForTest.map { ($0.0, $0.1) })
    precondition(flags[section.id]!.minY == 25 && flags[section.id]!.height == 22)
    precondition(flags[tied.id]!.minY == 49 && flags[tied.id]!.height == 14)
    precondition(flags[tempo.id]!.minY == 65 && flags[tempo.id]!.height == 14)
    precondition(header.markerForTest(tied.id)?.clickBounds.height == 16)
    precondition(header.markerForTest(tempo.id)?.clickBounds.height == 16)
    let small = NativeTimelineHeaderText.label("Chorus", color: 0, scale: 2, fontSize: 9)!
    let enlarged = NativeTimelineHeaderText.label("Chorus", color: 0, scale: 2, fontSize: TimelineHeaderBands.nameFontSize)!
    precondition(enlarged.width > small.width && enlarged.size.height > small.size.height)
    // Draw the real native implementation into a bitmap, including every flag
    // shape and label path. Sample interiors independently of antialiasing.
    let pixels = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(header.drawingForTest.bounds.width), pixelsHigh: 240,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: pixels)
    let cg = NSGraphicsContext.current!.cgContext
    cg.translateBy(x: 0, y: 240); cg.scaleBy(x: 1, y: -1)
    header.drawOriginalForTest(in: cg)
    NSGraphicsContext.restoreGraphicsState()
    func pixel(_ x: Int, _ y: Int) -> UInt32 {
        let color = pixels.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
        return UInt32((color.redComponent * 255).rounded()) << 16
            | UInt32((color.greenComponent * 255).rounded()) << 8 | UInt32((color.blueComponent * 255).rounded())
    }
    for y in [2, 8, 16] {
        precondition(pixel(200, y) == 0x705264 && pixel(470, y) == 0x885965,
                     "region fills retain their chosen colors from top to bottom")
    }
    precondition(pixel(62, 55) == 0x4080c0 && pixel(343, 72) == (JarasInterfaceTheme.current == .dark ? JarasTheme.displayHex : 0x202020),
        "normal flags and BPM display retain their original fills in the resized header")
    let (fill, endLine) = header.arrangementInkForTest()
    precondition(fill == CGRect(x: 140, y: 25, width: 160, height: 22),
        "the Part fills the available space all the way to the end of the song")
    precondition(endLine?.minX == 299.75 && endLine?.minY == 27.5,
        "the end line stays visible immediately beside the solid region edge")
    let partsForm = NameColorEditor(title: "Arrangement", initialName: "Chorus", initialColor: 0x40a050, save: { _, _ in })
    var loopForm = partsForm
    loopForm.fixedColor = TimelineMarker.loopSectionColor
    let form = NativeNameColorEditorView(editor: partsForm, locale: "en", finish: {})
    let sliders = form.subviews.compactMap { $0 as? NSSlider }
    precondition(sliders.count == 3 && sliders.allSatisfy { !$0.isHidden })
    form.update(editor: loopForm, locale: "en", finish: {})
    precondition(sliders.allSatisfy(\.isHidden) && form.intrinsicContentSize.height < NativeNameColorEditorView.height(for: partsForm),
        "Loop hides the color controls while keeping the name editor")
    form.update(editor: partsForm, locale: "en", finish: {})
    precondition(sliders.allSatisfy { !$0.isHidden })
    if CommandLine.arguments.contains("--bands-only") {
        print("NATIVE_HEADER_EXPANDED_REGION_AND_MARKER_BANDS_OK")
        exit(0)
    }
    try! pixels.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "/tmp/catlive-native-header-fixture.png"))
    func compareRetainedPixels(scale: CGFloat, offset: CGFloat, backing: CGFloat, name: String) {
        header.project(scale: scale, viewport: CGRect(x: offset, y: 0, width: 700, height: 240),
            layoutWidth: 200_000_000, displayScale: backing)
        let width = Int(header.drawingForTest.bounds.width * backing), height = Int(header.drawingForTest.bounds.height * backing)
        func context() -> CGContext {
            let value = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            value.translateBy(x: 0, y: CGFloat(height)); value.scaleBy(x: backing, y: -backing)
            return value
        }
        let reference = context(); header.drawOriginalForTest(in: reference)
        let retained = context(); header.drawingForTest.render(in: retained)
        let image = retained.makeImage()!, expected = reference.makeImage()!
        let bytes = image.dataProvider!.data! as Data, original = expected.dataProvider!.data! as Data
        var changed = 0, active = 0, maxDifference = 0, differenceTotal = 0
        for index in stride(from: 0, to: bytes.count, by: 4) {
            if bytes[index + 3] != 0 || original[index + 3] != 0 { active += 1 }
            guard (0..<4).contains(where: { bytes[index + $0] != original[index + $0] }) else { continue }
            changed += 1
            for channel in 0..<4 {
                let difference = abs(Int(bytes[index + channel]) - Int(original[index + channel]))
                maxDifference = max(maxDifference, difference); differenceTotal += difference
            }
        }
        print("RETAINED_HEADER_PIXELS \(name) \(backing)x: \(changed)/\(active) changed, max=\(maxDifference), total=\(differenceTotal)")
        // Integer retina projections match exactly. Fractional coverage may
        // round by one component; at1x three edge pixels of the half-point BPM
        // text image use a slightly different Core Animation interpolation.
        // macOS 27's unchanged baseline differs by 17 (three components, total
        // 96); keep this local tolerance while retaining the aggregate limit.
        if backing == 2 {
            precondition(maxDifference <= 1 && differenceTotal <= active / 100,
                "retained retina geometry/text must match the original within one antialias component")
            if name != "fractional" { precondition(changed == 0) }
        } else {
            precondition(maxDifference <= 17 && (differenceTotal <= active / 40 + 1 || (changed <= 3 && differenceTotal <= 96)),
                "1x differences must stay confined to antialias rounding of the original edges")
        }
        let rep = NSBitmapImageRep(cgImage: image)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "/tmp/catlive-native-header-retained-\(name)-\(Int(backing))x.png"))
        if name == "base" {
            for time in [region.startTime, region.endTime, ordinary.position, section.position, linked.position] {
                let column = Int(floor(time * scale * backing)), row = Int(150 * backing)
                let alpha = { (x: Int) in bytes[row * image.bytesPerRow + x * 4 + 3] }
                // A Part ends in the adjacent device column before the region edge.
                let hasPartEnd = time == region.endTime
                precondition(alpha(column) > 0 && (alpha(column - 1) > 0) == hasPartEnd && alpha(column + 1) == 0,
                    "Only a coincident Part end may occupy the preceding column")
            }
            let fillSamples = [2, 8, 16].flatMap { y in [CGPoint(x: 200, y: y), CGPoint(x: 470, y: y)] }
            for point in fillSamples + [CGPoint(x: 62, y: 36), CGPoint(x: 343, y: 56)] {
                let index = Int(point.y * backing) * image.bytesPerRow + Int(point.x * backing) * 4
                precondition(bytes[index..<(index + 4)] == original[index..<(index + 4)],
                    "retained region/flag/BPM fills keep exact RGBA values at the original positions")
            }
            // Render through the real backing root as well, with native input
            // sublayers above it. The retained drawing must stay at visual top.
            let root = context(); header.layer!.render(in: root)
            let rootImage = root.makeImage()!, rootBytes = rootImage.dataProvider!.data! as Data
            let index = Int(8 * backing) * rootImage.bytesPerRow + Int(200 * backing) * 4
            precondition(rootBytes[index..<(index + 4)] == original[index..<(index + 4)])
        }
    }
    for backing: CGFloat in [1, 2] {
        compareRetainedPixels(scale: 10, offset: 0, backing: backing, name: "base")
        compareRetainedPixels(scale: 0.5, offset: 0, backing: backing, name: "narrow")
        compareRetainedPixels(scale: 10.23, offset: 0, backing: backing, name: "fractional")
        compareRetainedPixels(scale: 25.3, offset: 1024, backing: backing, name: "clipped")
    }
    header.project(scale: 10, viewport: viewport, layoutWidth: 100_000, displayScale: 2)
    let markerLane = (song.markers ?? []).filter { !$0.isTempo }
    let targets = MarkerTargetGeometry.visible(markerLane, scale: 10, viewport: header.frame,
        facesLeft: false, regionEnds: song.markerRegionEnds, draggingID: nil, label: song.markerLabel)
    for target in targets {
        let actual = header.markerForTest(target.id)!
        precondition(actual.clickBounds.origin.x == target.left && actual.clickBounds.width == target.width,
            "native hit targets preserve the existing collision/8-point-minimum geometry")
    }
    precondition(header.markerForTest(linked.id)?.drag == nil && header.markerForTest(tempo.id)?.drag != nil)
    let originalIDs = Dictionary(uniqueKeysWithValues: (song.markers ?? []).compactMap { marker in
        header.markerForTest(marker.id).map { (marker.id, ObjectIdentifier($0)) }
    })
    // Following playback changes the real scroll origin on every tick. A
    // prepared header bucket must reuse both pixels and native input commands.
    let initialRedrawRequests = header.redrawRequestsForTest
    let initialMarkerConfigurations = header.markerConfigurationsForTest
    let initialRegionProjections = header.regionProjectionsForTest
    for index in 0..<160 {
        let offset = CGFloat(index) * 3.2
        header.needsDisplay = false
        header.project(scale: 10, viewport: CGRect(x: offset, y: 0, width: 700, height: 240),
            layoutWidth: 100_000, displayScale: 2)
        precondition(header.redrawRequestsForTest == initialRedrawRequests && header.markerConfigurationsForTest == initialMarkerConfigurations &&
            header.regionProjectionsForTest == initialRegionProjections,
            "continuous scroll inside prepared coverage must not redraw or rebuild targets")
        precondition(header.viewportForTest.minX == offset,
            "even a no-op projection keeps the live viewport for preview/cancel rerenders")
    }
    header.project(scale: 10, viewport: CGRect(x: 512, y: 0, width: 700, height: 240),
        layoutWidth: 100_000, displayScale: 2)
    precondition(header.redrawRequestsForTest == initialRedrawRequests + 1 && header.regionProjectionsForTest == initialRegionProjections + 1,
        "crossing a prepared bucket rebuilds the new coverage exactly once")
    header.needsDisplay = false
    precondition(!header.configure(configuration()), "unchanged content retains structural header preparation")
    header.project(scale: 10, viewport: CGRect(x: 512, y: 0, width: 700, height: 240),
        layoutWidth: 100_000, displayScale: 2)
    precondition(header.redrawRequestsForTest == initialRedrawRequests + 1 && header.regionProjectionsForTest == initialRegionProjections + 1,
        "an unchanged configure must not discard retained pixels during window layout")
    let originalName = song.parts[0].name
    song.parts[0].name = "Updated during layout"
    precondition(header.configure(configuration()), "actual contents invalidate without needing a new published revision")
    header.project(scale: 10, viewport: CGRect(x: 512, y: 0, width: 700, height: 240),
        layoutWidth: 100_000, displayScale: 2)
    precondition(header.redrawRequestsForTest == initialRedrawRequests + 2 && header.regionProjectionsForTest == initialRegionProjections + 2,
        "structural edits invalidate unchanged viewport geometry")
    song.parts[0].name = originalName; header.configure(configuration())
    header.project(scale: 10, viewport: viewport, layoutWidth: 100_000, displayScale: 2)
    let initialFrame = header.frame, initialBounds = header.bounds
    let retainedRegions = header.retainedRegionsForTest, retainedMarkers = header.retainedMarkersForTest
    let retainedBoundaries = header.retainedBoundariesForTest
    let commandsBeforeZoom = header.markerConfigurationsForTest
    // Panning can reveal a different part of a sticky name. A second
    // projection at the same scale and offset must reuse the resulting image.
    for index in 0..<80 {
        header.project(scale: 10 + CGFloat(index % 4) / 100, viewport: CGRect(x: CGFloat(index) * 6.4, y: 0, width: 700, height: 240),
            layoutWidth: 100_000, displayScale: 2)
        precondition(header.frame == initialFrame && header.bounds == initialBounds,
            "header backing geometry stays fixed within the horizontal bucket")
        for marker in song.markers ?? [] {
            if let view = header.markerForTest(marker.id), let identity = originalIDs[marker.id] {
                precondition(ObjectIdentifier(view) == identity)
            }
        }
        precondition(retainedRegions.allSatisfy { header.retainedRegionsForTest[$0.key] === $0.value } &&
            retainedMarkers.allSatisfy { header.retainedMarkersForTest[$0.key] === $0.value } &&
            retainedBoundaries.allSatisfy { header.retainedBoundariesForTest[$0.key] === $0.value },
            "zoom retains the same region, flag and boundary layers by UUID")
        let assignments = header.textAssignmentsForTest
        header.project(scale: 10 + CGFloat(index % 4) / 100, viewport: CGRect(x: CGFloat(index) * 6.4, y: 0, width: 700, height: 240),
            layoutWidth: 100_000, displayScale: 2)
        precondition(header.textAssignmentsForTest == assignments,
            "reprojecting identical visible and truncated strings must reuse their images")
        precondition(header.markerConfigurationsForTest == commandsBeforeZoom,
            "zoom reuses edit/menu commands instead of reconfiguring each marker")
        precondition(header.drawingForTest.superlayer === header.layer && header.drawingForTest.frame == header.tileForTest,
            "AppKit input reordering preserves the retained drawing below the native controls")
    }
    header.project(scale: 10, viewport: viewport, layoutWidth: 100_000, displayScale: 2)
    func event(_ type: NSEvent.EventType, view: NSView, x: CGFloat = 5, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.convert(CGPoint(x: (view as? MarkerEditClickView)?.clickBounds.minX ?? 0, y: (view as? MarkerEditClickView)?.clickBounds.minY ?? 0).applying(CGAffineTransform(translationX: x,y:5)), to: nil), modifierFlags: flags,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    let ordinaryView = header.markerForTest(ordinary.id)!
    ordinaryView.mouseDown(with: event(.leftMouseDown, view: ordinaryView))
    ordinaryView.mouseUp(with: event(.leftMouseUp, view: ordinaryView))
    precondition(seeks == [ordinary.id])
    ordinaryView.action?(); ordinaryView.optionClick?()
    header.markerForTest(linked.id)?.optionClick?()
    precondition(edits == [ordinary.id] && deletes == [ordinary.id], "linked flags retain edit but cannot be deleted")
    let tempoView = header.markerForTest(tempo.id)!
    let point = tempoView.convert(CGPoint(x: tempoView.clickBounds.minX + 5, y: tempoView.clickBounds.minY + 5), to: nil)
    func dragEvent(_ type: NSEvent.EventType, delta: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: CGPoint(x: point.x + delta, y: point.y), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    tempoView.mouseDown(with: dragEvent(.leftMouseDown, delta: 0))
    header.needsDisplay = false
    let beforePreview = header.regionProjectionsForTest
    let redrawsBeforePreview = header.redrawRequestsForTest
    tempoView.mouseDragged(with: dragEvent(.leftMouseDragged, delta: 15.25))
    precondition(header.redrawRequestsForTest == redrawsBeforePreview + 1 && header.regionProjectionsForTest == beforePreview + 1,
        "a local preview invalidates a geometrically unchanged projection")
    precondition(header.previewForTest?.position == 35.525 && moved.isEmpty,
        "native marker drag changes only local preview before release")
    header.configure(configuration())
    header.project(scale: 11, viewport: CGRect(x: 10_000, y: 0, width: 700, height: 240), layoutWidth: 100_000, displayScale: 2)
    precondition(header.markerForTest(tempo.id) === tempoView, "active drag stays mounted across zoom, structural refresh and offscreen pan")
    tempoView.mouseDragged(with: dragEvent(.leftMouseDragged, delta: 18.75))
    tempoView.mouseUp(with: dragEvent(.leftMouseUp, delta: 20.25))
    precondition(moved.count == 1 && moved[0].position == 36.025 && header.previewForTest?.position == 36.025,
        "release retains the final preview until the project acknowledges the move")
    header.configure(configuration())
    precondition(header.previewForTest?.position == 36.025,
        "a stale project refresh must not bounce the marker back")
    if let index = song.markers?.firstIndex(where: { $0.id == tempo.id }) {
        song.markers?[index] = moved[0]
    }
    header.configure(configuration())
    precondition(header.previewForTest == nil,
        "the acknowledged project position replaces the retained preview")
    header.project(scale: 10, viewport: viewport, layoutWidth: 100_000, displayScale: 2)
    let nextTempo = header.markerForTest(tempo.id)!
    nextTempo.mouseDown(with: event(.leftMouseDown, view: nextTempo))
    nextTempo.mouseDragged(with: event(.leftMouseDragged, view: nextTempo, x: 12))
    precondition(header.previewForTest != nil)
    header.needsDisplay = false
    let beforeCancellation = header.regionProjectionsForTest
    let redrawsBeforeCancellation = header.redrawRequestsForTest
    NativeTimelineInputGate.shared.setBlocked(true, for: window)
    precondition(header.redrawRequestsForTest == redrawsBeforeCancellation + 1 && header.regionProjectionsForTest == beforeCancellation + 1,
        "cancellation invalidates the retained preview pixels and commands")
    NativeTimelineInputGate.shared.setBlocked(false, for: window)
    nextTempo.mouseUp(with: event(.leftMouseUp, view: nextTempo))
    precondition(header.previewForTest == nil && moved.count == 1, "modal cancellation restores a local preview without committing")
    let text = NativeTimelineHeaderText.label("ÁÉção chorus", color: 0xffffff, scale: 2)!
    precondition(NativeTimelineHeaderText.label("ÁÉção chorus", color: 0xffffff, scale: 2) === text)
    let standard = NativeTimelineHeaderText.label("ÁÉção chorus", color: 0xffffff, scale: 1)!
    precondition(standard.rasterScale == 1 && text.rasterScale == 2 && text !== standard &&
        standard === NativeTimelineHeaderText.label("ÁÉção chorus", color: 0xffffff, scale: 1),
        "cache each header glyph at its display resolution")
    let huge = CGRect(x: 108_000_123, y: 0, width: 700, height: 240)
    // A region covering hours must still retain only viewport-sized geometry;
    // its offscreen name/identifier cannot become a document-sized bitmap.
    var longRegion = region; longRegion.endTime = 3600
    var distantMarker = section; distantMarker.position = Double(huge.minX + 100) / 81920
    song.parts = [longRegion]; song.markers = [distantMarker]
    header.configure(configuration())
    header.project(scale: 81920, viewport: huge, layoutWidth: 200_000_000, displayScale: 2)
    precondition(header.frame.origin == .zero && header.frame.width == 200_000_000 &&
        header.drawingForTest.frame.contains(huge) && header.drawingForTest.bounds.width <= 700 + 1536,
        "far-right maximum zoom keeps drawing bounded inside a stable document container")
    compareRetainedPixels(scale: 81920, offset: huge.minX, backing: 2, name: "far-right")
    func assertBounded(_ layer: CALayer) {
        precondition(layer.bounds.width.isFinite && layer.bounds.height.isFinite &&
            layer.bounds.width <= header.drawingForTest.bounds.width && layer.bounds.height <= header.drawingForTest.bounds.height,
            "retained layer backings stay within the prepared tile even at maximum zoom")
        precondition((layer.animationKeys() ?? []).isEmpty, "native zoom projections never start implicit animations")
        if let contents = layer.contents {
            let image = contents as! CGImage
            precondition(image.height <= 32 && image.width <= Int(header.drawingForTest.bounds.width * 2),
                "only small, unscaled label images own raster pixels")
        }
        if let mask = layer.mask { assertBounded(mask) }
        for child in layer.sublayers ?? [] { assertBounded(child) }
    }
    assertBounded(header.drawingForTest)
    precondition(header.retainedRegionsForTest.count == 1 && header.retainedMarkersForTest.count == 1 &&
        header.retainedBoundariesForTest.isEmpty, "offscreen nodes are removed rather than accumulating during pan")
    song.markers = [ordinary, tempo]; song.parts = [region]
    var hiddenBands = configuration()
    hiddenBands.showRegions = false
    header.configure(hiddenBands)
    header.project(scale: 10, viewport: viewport, layoutWidth: 100_000, displayScale: 2)
    precondition(header.identifiersForTest.isEmpty && header.markerForTest(ordinary.id) == nil)
    precondition(header.markersForTest.first?.0 == tempo.id && header.markersForTest.first?.1.minY == 1)
    hiddenBands.showRegions = true; hiddenBands.showTempo = false
    header.configure(hiddenBands)
    header.project(scale: 10, viewport: viewport, layoutWidth: 100_000, displayScale: 2)
    precondition(header.identifiersForTest.count == 1 && header.markerForTest(tempo.id) == nil)
    precondition(header.markersForTest.first?.0 == ordinary.id && header.markersForTest.first?.1.minY == 49)
    song.markers = []; song.parts = []
    header.configure(configuration()); header.project(scale: 10, viewport: viewport, layoutWidth: 100_000, displayScale: 2)
    precondition(header.markersForTest.isEmpty && header.identifiersForTest.isEmpty && header.markerForTest(tempo.id) == nil)
    precondition(header.retainedRegionsForTest.isEmpty && header.retainedMarkersForTest.isEmpty && header.retainedBoundariesForTest.isEmpty)
    header.configure(nil)
    print("NATIVE_HEADER_OK:1x/2x reference pixels, retained layer/image reuse, bounded geometry, region labels/colors, marker collision/input parity, captured drag and cancellation")
}
MainActor.assumeIsolated { runNativeHeaderTests() }

private final class HeaderTestDocument: NSView {
    override var isFlipped: Bool { true }
}
@MainActor private func headerResidentBytes() -> UInt64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    precondition(result == KERN_SUCCESS)
    return info.resident_size
}
@MainActor private func runWorldCoordinateHeaderTests() {
    let memoryBefore = headerResidentBytes()
    var peakMemory = memoryBefore
    for (name, scale, seconds, endDocument) in [
        ("six-hours", CGFloat(20), 21600.0, false),
        ("max-zoom-six-hours", CGFloat(81920), 21600.0, false),
        ("end-of-document", CGFloat(81920), 21600.0, true)
    ] {
        let world = seconds * scale
        let duration = 600.0 / scale
        let region = Part(id: UUID(), name: "Six hour region", startTime: seconds, endTime: seconds + duration, color: 0x705264)
        let marker = TimelineMarker(id: UUID(), name: "Late marker", position: seconds + 100 / scale, color: 0x40a050)
        let tempo = TimelineMarker(id: UUID(), name: "TEMPO", position: seconds + 350 / scale, color: 0x999999, tempoBPM: 120, tempoBeats: 4, tempoUnit: 4)
        let song = Song(id: UUID(), name: name, duration: seconds + duration, bpm: 120, tracks: [], parts: [region], markers: [marker, tempo])
        let width: CGFloat = endDocument ? world + 650 : world + 8192
        let offset: CGFloat = endDocument ? width - 700 : world - 50
        let window = NSWindow(contentRect: CGRect(x: -10000, y: 0, width: 700, height: 240), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 700, height: 240))
        scroll.drawsBackground = false
        let document = HeaderTestDocument(frame: CGRect(x: 0, y: 0, width: width, height: 240))
        scroll.documentView = document; window.contentView = scroll
        let header = NativeTimelineHeaderView(); document.addSubview(header)
        var edits: [UUID] = [], seeks: [UUID] = [], moves: [TimelineMarker] = [], regionEdits = 0
        var resizeEvents: [(CGFloat, Bool, Int)] = []
        let regionInput = RegionRightClick(edit: { regionEdits += 1 }, drag: { resizeEvents.append(($0, $1, $2)) })
        let config = NativeTimelineHeaderConfiguration(song: song, lanes: RegionLanes(parts: [region]), rulerSections: song.tempoSections(until: song.timelineScrollEnd), parentIDs: [],
            regionTargets: [.init(id: region.id, start: region.startTime, end: region.endTime, lane: 0,
                edgePadding: 10, selected: false, pinned: false, input: regionInput)],
            edit: { edits.append($0.id) }, rename: { _, _, _ in }, delete: { _ in }, confirmDelete: { _ in }, seek: { seeks.append($0.id) }, move: { moves.append($0) })
        header.configure(config)
        scroll.contentView.scroll(to: CGPoint(x: offset, y: 0)); scroll.reflectScrolledClipView(scroll.contentView)
        header.project(scale: scale, viewport: CGRect(x: offset, y: 0, width: 700, height: 240), layoutWidth: width, displayScale: 2)
        let stableFrame = header.frame, stableBounds = header.bounds
        let drawing = header.drawingForTest
        precondition(drawing.frame == header.tileForTest && drawing.bounds.width <= 2236)
        // Render through the document-sized backing root into a bounded tile.
        // This catches precision loss from large CALayer positions, as well as
        // accidental tile-local/world-coordinate mixing.
        func context() -> CGContext {
            let tile = header.tileForTest
            let pixelsWide = Int(tile.width * 2), pixelsHigh = Int(tile.height * 2)
            let result = CGContext(data: nil, width: pixelsWide, height: pixelsHigh, bitsPerComponent: 8,
                bytesPerRow: pixelsWide * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            result.translateBy(x: 0, y: CGFloat(pixelsHigh)); result.scaleBy(x: 2, y: -2)
            return result
        }
        let reference = context(); header.drawOriginalForTest(in: reference)
        let composite = context(); composite.translateBy(x: -header.tileForTest.minX, y: 0)
        header.layer!.render(in: composite)
        let original = reference.makeImage()!.dataProvider!.data! as Data
        let rendered = composite.makeImage()!.dataProvider!.data! as Data
        var totalDifference = 0, maxDifference = 0
        for index in original.indices {
            let delta = abs(Int(original[index]) - Int(rendered[index]))
            totalDifference += delta; maxDifference = max(maxDifference, delta)
        }
        precondition(maxDifference <= 1 && totalDifference <= 200,
            "root layer preserves distant-origin pixels exactly apart from original subpixel antialias: \(name), max=\(maxDifference), total=\(totalDifference)")
        print("FIXED_HEADER_WORLD_PIXELS \(name): max=\(maxDifference) total=\(totalDifference)")
        let ordinary = header.markerForTest(marker.id)!
        precondition(abs(ordinary.convert(ordinary.clickBounds.origin, to: document).x - (world + 100)) < 0.00001,
            "marker input remains in the same document position: \(name)")
        func event(_ type: NSEvent.EventType, view: NSView, point: CGPoint, delta: CGFloat = 0) -> NSEvent {
            var point = view.convert(point, to: nil); point.x += delta
            return NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        let click = CGPoint(x: ordinary.clickBounds.minX + 5, y: ordinary.clickBounds.minY + 5)
        precondition(ordinary.visibleRect.contains(click), "marker remains visible through a scrolled document: \(name)")
        precondition(RightClickRouter.shared.handle(event(.rightMouseDown, view: ordinary, point: click)),
            "real right-click router resolves the visible projected marker: \(name)")
        precondition(edits == [marker.id])
        ordinary.mouseDown(with: event(.leftMouseDown, view: ordinary, point: click))
        ordinary.mouseUp(with: event(.leftMouseUp, view: ordinary, point: click))
        precondition(seeks == [marker.id])
        precondition(header.markerForTest(tempo.id)?.drag == nil, "tempo markers inside songs retain their protected behavior")
        let moving = header.markerForTest(marker.id)!
        precondition(moving.drag != nil)
        let down = event(.leftMouseDown, view: moving, point: click)
        let initial = down.locationInWindow
        func markerEvent(_ type: NSEvent.EventType, delta: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: CGPoint(x: initial.x + delta, y: initial.y), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        moving.mouseDown(with: down)
        moving.mouseDragged(with: markerEvent(.leftMouseDragged, delta: 15.25))
        moving.mouseUp(with: markerEvent(.leftMouseUp, delta: 20.25))
        let expectedPosition = song.markerDragPosition(marker, to: marker.position + 20.25 / scale,
            pixelsPerSecond: scale, free: NSEvent.modifierFlags.contains(.shift))
        precondition(moves.count == 1 && abs(moves[0].position - expectedPosition) < 1e-9,
            "captured marker drag keeps exact document delta at distant origins: \(name)")
        header.configure(config)
        header.project(scale: scale, viewport: CGRect(x: offset, y: 0, width: 700, height: 240), layoutWidth: width, displayScale: 2)
        let regionView = header.regionViewForTest.subviews.compactMap { $0 as? RegionRightClickView }.first!
        let left = world - 8 - regionView.convert(.zero, to: document).x
        precondition(regionView.visibleRect.contains(CGPoint(x: left, y: 8)))
        let resizeDown = event(.leftMouseDown, view: regionView, point: CGPoint(x: left, y: 8))
        regionView.mouseDown(with: resizeDown)
        regionView.mouseDragged(with: event(.leftMouseDragged, view: regionView, point: CGPoint(x: left, y: 8), delta: 12))
        regionView.mouseUp(with: event(.leftMouseUp, view: regionView, point: CGPoint(x: left, y: 8), delta: 12))
        precondition(resizeEvents.count == 2 && resizeEvents.allSatisfy { $0.0 == 12 && $0.2 == -1 } && resizeEvents.last!.1,
            "region left-edge resize keeps correct cursor side and delta: \(name)")
        let right = region.endTime * scale + 8 - regionView.convert(.zero, to: document).x
        precondition(regionView.visibleRect.contains(CGPoint(x: right, y: 8)))
        regionView.mouseDown(with: event(.leftMouseDown, view: regionView, point: CGPoint(x: right, y: 8)))
        regionView.mouseDragged(with: event(.leftMouseDragged, view: regionView, point: CGPoint(x: right, y: 8), delta: -12))
        regionView.mouseUp(with: event(.leftMouseUp, view: regionView, point: CGPoint(x: right, y: 8), delta: -12))
        precondition(resizeEvents.count == 4 && resizeEvents.suffix(2).allSatisfy { $0.0 == -12 && $0.2 == 1 } && resizeEvents.last!.1,
            "region right-edge resize keeps correct cursor side and delta: \(name)")
        let menu = regionView.regionMenu(); let edit = menu.items.first!
        precondition(edit.target === regionView)
        _ = regionView.perform(edit.action!)
        precondition(regionEdits == 1, "region context-menu action still targets the same region: \(name)")
        let preparedStart = header.tileForTest.minX
        // Translation crosses buckets but cannot mutate either ancestor's AppKit geometry.
        for step in 0..<12 {
            let nextOffset = max(0, offset - CGFloat(step) * 512)
            header.project(scale: scale, viewport: CGRect(x: nextOffset, y: 0, width: 700, height: 240), layoutWidth: width, displayScale: 2)
            precondition(header.frame == stableFrame && header.bounds == stableBounds && header.regionViewForTest.frame == stableFrame,
                "prepared tile changes never move/resize header ancestors: \(name)")
            precondition(header.drawingForTest.bounds.width <= 2236 && header.drawingForTest.contents == nil && header.layer?.contents == nil,
                "document-sized containers have no raster contents: \(name)")
            header.displayIfNeeded(); header.layer?.displayIfNeeded()
        }
        precondition(header.tileForTest.minX < preparedStart)
        peakMemory = max(peakMemory, headerResidentBytes())
        window.close()
        print("FIXED_HEADER_WORLD_OK \(name): marker seek/drag/right-click, region resize/menu, fixed ancestors, bounded drawing")
    }
    precondition(peakMemory - memoryBefore < 64 * 1024 * 1024,
        "growing the empty container to 1.7 billion points must not allocate a document-sized bitmap")
    print("FIXED_HEADER_MEMORY deltaMiB=\(Double(peakMemory - memoryBefore) / 1048576)")
}
MainActor.assumeIsolated { runWorldCoordinateHeaderTests() }



private final class MarkerInputTestWindow: NSWindow {
    var keyForTest = true
    override var isKeyWindow: Bool { keyForTest }
}

@MainActor private func runMarkerInputMutationTests() {
    let window = MarkerInputTestWindow(contentRect: NSRect(x:-12000,y:0,width:700,height:240),styleMask:[.titled],backing:.buffered,defer:false)
    let document = NSView(frame:CGRect(x:0,y:0,width:1000000,height:240))
    window.contentView=document
    let header=NativeTimelineHeaderView();document.addSubview(header)
    var markers=(0..<100).map { TimelineMarker(id:UUID(),name:"Marker \($0)",position:Double($0)*4+5,color:0x40a050) }
    var song=Song(id:UUID(),name:"Marker input mutations",duration:5000,bpm:120,tracks:[],parts:[],markers:markers)
    var edits:[UUID]=[],deletes:[UUID]=[],seeks:[UUID]=[], editedNames:[String]=[]
    func configure() {
        header.configure(.init(song:song,lanes:RegionLanes(parts:[]), rulerSections: song.tempoSections(until: song.timelineScrollEnd), parentIDs:[],regionTargets:[],
            edit:{edits.append($0.id); editedNames.append($0.name)},rename:{_,_,_ in},delete:{deletes.append($0)}, confirmDelete:{deletes.append($0)}, seek:{seeks.append($0.id)},move:{_ in}))
    }
    configure()
    var seen:[ObjectIdentifier:MarkerEditClickView]=[:], observers:[NSObjectProtocol]=[]
    var frameChanges=0
    func remember() {
        for marker in markers {
            guard let view=header.markerForTest(marker.id),seen[ObjectIdentifier(view)]==nil else {continue}
            seen[ObjectIdentifier(view)]=view;view.postsFrameChangedNotifications=true
            observers.append(NotificationCenter.default.addObserver(forName:NSView.frameDidChangeNotification,object:view,queue:nil){_ in frameChanges += 1})
        }
    }
    let viewport=CGRect(x:0,y:0,width:700,height:240)
    header.project(scale:1,viewport:viewport,layoutWidth:1000000,displayScale:2);remember()
    let initialCount=seen.count
    let initialSubviews=header.subviews.map(ObjectIdentifier.init)
    let initialLayers=seen.mapValues { $0.layer.map(ObjectIdentifier.init) }
    for iteration in 0..<160 {
        let scale=CGFloat([1,4,12,37,84,128][iteration%6])
        let left=CGFloat((iteration%5)*300)
        header.project(scale:scale,viewport:CGRect(x:left,y:0,width:700,height:240),layoutWidth:1000000,displayScale:2)
        remember()
    }
    for observer in observers {NotificationCenter.default.removeObserver(observer)}
    print("MARKER_MUTATIONS initial=\(initialCount) instances=\(seen.count) frameChanges=\(frameChanges)")
    precondition(header.subviews.map(ObjectIdentifier.init)==initialSubviews && seen.allSatisfy { initialLayers[$0.key] == $0.value.layer.map(ObjectIdentifier.init) },
        "input views and layers remain attached with unchanged identity after warmup")
    precondition(initialCount==100 && seen.count==100 && frameChanges==0,
        "zoom must not remount, move or resize marker inputs")
    precondition(seen.values.allSatisfy { $0.trackingAreas.isEmpty && $0.layer?.contents == nil },
        "marker inputs have no per-marker tracking or document-sized raster")
    header.updateTrackingAreas()
    precondition(header.trackingAreas.count==1,"one marker-band tracking area serves all targets")
    header.project(scale:10,viewport:viewport,layoutWidth:1000000,displayScale:2)
    let first=header.markerForTest(markers[0].id)!
    let rect=first.clickBounds
    precondition(window.isKeyWindow && !NativeTimelineInputGate.shared.isBlocked(window))
    NSCursor.arrow.set()
    func mouse(_ type:NSEvent.EventType,_ point:CGPoint,flags:NSEvent.ModifierFlags=[])->NSEvent {
        NSEvent.mouseEvent(with:type,location:header.convert(point,to:nil),modifierFlags:flags,timestamp:0,
            windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:1)!
    }
    let point=CGPoint(x:rect.midX,y:rect.midY)
    header.mouseMoved(with:mouse(.mouseMoved,point))
    precondition(NSCursor.current === NSCursor.arrow,"ordinary marker keeps the standard pointer while remaining draggable")
    precondition(MarkerEditClickView.usesMoveCursor(for:mouse(.mouseMoved,point)))
    precondition(RightClickRouter.shared.handle(mouse(.rightMouseDown,point)))
    precondition(edits.last==markers[0].id)
    precondition(RightClickRouter.shared.handle(mouse(.leftMouseDown,point,flags:.option)))
    precondition(deletes.last==markers[0].id)
    header.project(scale:10,viewport:CGRect(x:20000,y:0,width:700,height:240),layoutWidth:1000000,displayScale:2)
    precondition(header.markerForTest(markers[0].id) === first && first.clickBounds.isNull)
    precondition(NSCursor.current === NSCursor.arrow,"stationary hovered marker culling clears move cursor")
    precondition(!MarkerEditClickView.usesMoveCursor(for:mouse(.mouseMoved,point)))
    precondition(!RightClickRouter.shared.handle(mouse(.rightMouseDown,point)),"inactive pooled input cannot steal old click")
    song.markers?[0].name = "Updated while pooled"; configure()
    header.project(scale:10,viewport:viewport,layoutWidth:1000000,displayScale:2)
    precondition(header.markerForTest(markers[0].id) === first)
    precondition(RightClickRouter.shared.handle(mouse(.rightMouseDown,point)) && editedNames.last == "Updated while pooled",
        "returning pooled input receives the latest immutable marker callback")
    header.mouseMoved(with:mouse(.mouseMoved,point))
    precondition(NSCursor.current === NSCursor.arrow)
    window.keyForTest=false;NSCursor.pointingHand.set()
    header.mouseMoved(with:mouse(.mouseMoved,point))
    header.project(scale:10,viewport:CGRect(x:20000,y:0,width:700,height:240),layoutWidth:1000000,displayScale:2)
    precondition(NSCursor.current === NSCursor.pointingHand,"unfocused culling cannot change the active window cursor")
    window.keyForTest=true
    header.project(scale:10,viewport:viewport,layoutWidth:1000000,displayScale:2)
    header.mouseMoved(with:mouse(.mouseMoved,point))
    precondition(NSCursor.current === NSCursor.arrow)
    song.markers?.removeAll{$0.id==markers[0].id};configure()
    precondition(NSCursor.current === NSCursor.arrow && header.markerForTest(markers[0].id)==nil,
        "structural deletion clears cursor before removing the hovered target")
    markers=(0..<500).map {TimelineMarker(id:UUID(),name:"Pool \($0)",position:Double($0)*5+5,color:0x40a050)}
    song.markers=markers;configure()
    for index in 0..<36 {
        header.project(scale:100,viewport:CGRect(x:CGFloat(index)*7000,y:0,width:700,height:240),layoutWidth:1000000,displayScale:2)
        let retained=markers.compactMap{header.markerForTest($0.id)}
        let inactive=retained.filter{$0.clickBounds.isNull}
        precondition(inactive.count<=128,"retained inactive marker input pool stays bounded")
    }
    print("MARKER_STABLE_INPUT_POOL_CURSOR_CULL_DELETE_OPTION_ROUTING_AND_NO_RASTER_OK")
    NSCursor.arrow.set()
    window.close()
}
MainActor.assumeIsolated { runMarkerInputMutationTests() }

@MainActor private func runDenseTempoHeaderTests() {
    for positions in [[0.1, 0.15, 100.0], [0.1, 0.1, 100.0]] {
        let cluster = positions.map { TimelineMarker(id: UUID(), name: "TEMPO", position: $0,
            color: 0x999999, tempoBPM: 120, tempoBeats: 4, tempoUnit: 4) }
        let widths = Dictionary(uniqueKeysWithValues: cluster.map { ($0.id, 48.0) })
        let layout = NativeTimelineMarkerLayout(cluster, drawingWidths: widths, inputWidths: widths, regionEnds: [:])
        for scale in [0.5, 1, 2, 4, 8, 16] {
            var visible: Set<UUID> = []
            layout.forEachTempoProjection(scale: scale, viewport: CGRect(x: 0, y: 0, width: 700, height: 240), draggingID: nil) { marker, _, width, _ in
                if width >= 18 { visible.insert(marker.id) }
            }
            precondition(visible.contains(cluster[1].id), "The last tempo in a dense column must keep its head when there is room after it")
        }
    }
    let markers = (0..<12000).map { index in
        TimelineMarker(id: UUID(), name: "TEMPO", position: Double(index) / 8,
            color: 0x999999, tempoBPM: 120 + Double(index % 23), tempoBeats: 4, tempoUnit: 4)
    }
    let widths = Dictionary(uniqueKeysWithValues: markers.map { ($0.id, 48.0) })
    let layout = NativeTimelineMarkerLayout(markers, drawingWidths: widths, inputWidths: widths, regionEnds: [:])
    let viewport = CGRect(x: 0, y: 0, width: 700, height: 240)
    var rawVisits = 0, denseVisits = 0
    layout.forEachProjection(scale: 0.4, viewport: viewport, draggingID: nil) { _, _, _, _ in rawVisits += 1 }
    layout.forEachTempoProjection(scale: 0.4, viewport: viewport, draggingID: nil) { _, _, _, _ in denseVisits += 1 }
    precondition(rawVisits == 12000 && denseVisits <= 89, "Dense tempo projection must scale with screen columns instead of marker count")
    var dragged: Set<UUID> = []
    layout.forEachTempoProjection(scale: 0.4, viewport: viewport, draggingID: markers[7].id) { marker, _, _, target in
        if target != nil { dragged.insert(marker.id) }
    }
    precondition(dragged.contains(markers[7].id), "An actively dragged tempo must remain editable even within a dense column")
    var offscreenVisits = 0
    layout.forEachTempoProjection(scale: 1, viewport: CGRect(x: 10000, y: 0, width: 700, height: 240), draggingID: nil) { _, _, _, _ in offscreenVisits += 1 }
    precondition(offscreenVisits == 0, "The sorted index must avoid visiting all offscreen tempos")

    let song = Song(id: UUID(), name: "Dense tempo ramp", duration: 1500, bpm: 120, tracks: [], parts: [], markers: markers)
    let window = MarkerInputTestWindow(contentRect: CGRect(x: -12000, y: 0, width: 700, height: 240),
        styleMask: [.titled], backing: .buffered, defer: false)
    let document = NSView(frame: CGRect(x: 0, y: 0, width: 100000, height: 240))
    window.contentView = document
    let header = NativeTimelineHeaderView()
    document.addSubview(header)
    var edited: UUID?, deleted: UUID?, sought: UUID?
    header.configure(.init(song: song, lanes: RegionLanes(parts: []), rulerSections: song.tempoSections(until: song.timelineScrollEnd), parentIDs: [], regionTargets: [],
        edit: { edited = $0.id }, rename: { _, _, _ in }, delete: { deleted = $0 }, confirmDelete: { deleted = $0 }, seek: { sought = $0.id }, move: { _ in }))
    // Warm the largest projected set once. Subsequent zoom frames represent
    // different logical markers using the exact same attached native views.
    header.project(scale: 8, viewport: viewport, layoutWidth: 100000, displayScale: 2)
    let warmInputs = header.subviews.compactMap { $0 as? MarkerEditClickView }
    let warmIdentity = Set(warmInputs.map(ObjectIdentifier.init))
    let warmLayers = Dictionary(uniqueKeysWithValues: warmInputs.map { (ObjectIdentifier($0), $0.layer.map(ObjectIdentifier.init)) })
    var owners: [ObjectIdentifier: UUID] = [:], rebindings = 0
    func mouse(_ type: NSEvent.EventType, _ point: CGPoint, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: header.convert(point, to: nil), modifierFlags: flags,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    var frames: [Double] = [], peakProjected = 0, peakInputs = 0, peakMarkerLayers = 0
    for index in 0..<140 {
        let scale = [0.4, 0.5, 0.8, 1.2, 2.0, 4.0, 8.0][index % 7]
        let start = ProcessInfo.processInfo.systemUptime
        header.project(scale: scale, viewport: viewport, layoutWidth: 100000, displayScale: 2)
        frames.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        let projected = header.markersForTest.count
        let active = header.subviews.compactMap { $0 as? MarkerEditClickView }.filter { !$0.clickBounds.isNull }.count
        peakProjected = max(peakProjected, projected); peakInputs = max(peakInputs, active)
        peakMarkerLayers = max(peakMarkerLayers, header.retainedMarkersForTest.count)
        precondition(projected <= Int(ceil(header.tileForTest.width / 8)) + 2 && active <= projected)
        precondition(header.retainedMarkersForTest.count <= 1, "Collapsed tempo stems share one shape instead of thousands of layer stacks")
        let current = header.subviews.compactMap { $0 as? MarkerEditClickView }
        precondition(Set(current.map(ObjectIdentifier.init)) == warmIdentity && current.allSatisfy {
            $0.window === window && warmLayers[ObjectIdentifier($0)] == $0.layer.map(ObjectIdentifier.init)
        }, "Dense zoom must reuse attached inputs and their layers after warmup, not recreate views per marker ID")
        for (id, _, _) in header.markersForTest {
            guard let input = header.markerForTest(id), !input.clickBounds.isNull else { continue }
            let identity = ObjectIdentifier(input)
            if let previous = owners[identity], previous != id { rebindings += 1 }
            owners[identity] = id
        }
        let target = header.markersForTest.first { _, rect, _ in rect.minX >= 8 && rect.minX < 600 }!.0
        let input = header.markerForTest(target)!
        let point = CGPoint(x: input.clickBounds.midX, y: input.clickBounds.midY)
        precondition(RightClickRouter.shared.handle(mouse(.rightMouseDown, point)) && edited == target,
            "A recycled marker input must edit its currently projected marker")
        precondition(RightClickRouter.shared.handle(mouse(.leftMouseDown, point, flags: .option)) && deleted == target,
            "Option-delete must follow the new marker identity after recycling")
        input.mouseDown(with: mouse(.leftMouseDown, point)); input.mouseUp(with: mouse(.leftMouseUp, point))
        precondition(sought == target, "A recycled marker input must seek the current marker")
    }
    precondition(rebindings > 1000, "The fixture must actually replace dense tempo representatives repeatedly")
    // A pending click owns its original identity even while its marker goes
    // offscreen; it must not become a click on the recycled destination.
    let heldID = header.markersForTest.first { $0.1.minX >= 8 && $0.1.minX < 600 }!.0
    let held = header.markerForTest(heldID)!
    let heldPoint = CGPoint(x: held.clickBounds.midX, y: held.clickBounds.midY)
    held.mouseDown(with: mouse(.leftMouseDown, heldPoint))
    header.project(scale: 8, viewport: CGRect(x: 5000, y: 0, width: 700, height: 240), layoutWidth: 100000, displayScale: 2)
    precondition(header.markerForTest(heldID) === held && held.hasActiveProjectedGesture,
        "A marker with an active gesture cannot be rebound to another identity")
    held.mouseUp(with: mouse(.leftMouseUp, heldPoint))
    precondition(sought == heldID, "A pending marker click retains the original captured seek")
    let sorted = frames.dropFirst().sorted()
    print("DENSE_TEMPO_HEADER_12000 raw=\(rawVisits) indexed=\(denseVisits) peakProjected=\(peakProjected) peakInputs=\(peakInputs) peakMarkerLayers=\(peakMarkerLayers) medianMS=\(sorted[sorted.count/2]) p95MS=\(sorted[Int(Double(sorted.count-1)*0.95)])")
    header.project(scale: 300, viewport: CGRect(x: 0, y: 0, width: 700, height: 240), layoutWidth: 100000, displayScale: 2)
    let visible = header.markersForTest.filter { $0.1.minX >= 0 && $0.1.minX <= 700 }
    precondition(visible.count == 19 && visible.allSatisfy { $0.1.width >= 18 }, "Zooming in restores each tempo's distinct flag and label")
    header.configure(nil)
    precondition(header.markersForTest.isEmpty && header.retainedMarkersForTest.isEmpty)
    window.close()
    print("DENSE_TEMPO_INPUT_REUSE_140_ZOOM_FRAMES_CURRENT_EDIT_DELETE_SEEK_AND_ACTIVE_GESTURE_OK rebindings=\(rebindings)")
    print("DENSE_TEMPO_SCREEN_BOUND_INPUT_STEM_BATCH_CULL_DRAG_AND_ZOOM_DETAIL_OK")
}
MainActor.assumeIsolated { runDenseTempoHeaderTests() }

@MainActor private func testResizeKeepsFreshHeaderCommands() {
    let marker = TimelineMarker(id: UUID(), name: "Editable", position: 3, color: 0x40a050)
    let song = Song(id: UUID(), name: "Commands", duration: 60, bpm: 120, tracks: [], parts: [], markers: [marker])
    let header = NativeTimelineHeaderView()
    var invoked = 0
    func configuration(_ generation: Int) -> NativeTimelineHeaderConfiguration {
        .init(song: song, lanes: RegionLanes(parts: []), rulerSections: song.tempoSections(until: song.timelineScrollEnd), parentIDs: [], regionTargets: [],
            edit: { _ in invoked = generation }, rename: { _, _, _ in }, delete: { _ in invoked = generation }, confirmDelete: { _ in invoked = generation },
            seek: { _ in invoked = generation }, move: { _ in invoked = generation })
    }
    header.configure(configuration(1))
    header.project(scale: 10, viewport: CGRect(x: 0, y: 0, width: 700, height: 240), layoutWidth: 1000, displayScale: 2)
    let prepared = header.redrawRequestsForTest
    for generation in 2...81 {
        precondition(!header.configure(configuration(generation)), "Replacing callbacks alone retains marker measurements")
        guard let input = header.markerForTest(marker.id) else { preconditionFailure("visible marker keeps its input") }
        input.action?()
        precondition(invoked == generation, "Retained marker must call the latest editor/session closure")
    }
    precondition(header.redrawRequestsForTest == prepared, "Command updates must not rebuild marker pixels")
    header.configure(nil)
    print("HEADER_RESIZE_RETAINS_CONTENT_WITH_FRESH_INPUT_CALLBACKS_OK")
}
MainActor.assumeIsolated { testResizeKeepsFreshHeaderCommands() }

@MainActor private func testMovementLockCancelsMarkerPreviewAndKeepsEditors() {
    let cue = TimelineMarker(id: UUID(), name: "Cue", position: 3, color: 0x40a050)
    let tempo = TimelineMarker(id: UUID(), name: "TEMPO", position: 8, color: 0x999999, tempoBPM: 120)
    let song = Song(id: UUID(), name: "Locked header", duration: 60, bpm: 120, tracks: [], parts: [], markers: [cue, tempo])
    let header = NativeTimelineHeaderView()
    var moved = 0, edited = 0, sought = 0
    func configuration(locked: Bool) -> NativeTimelineHeaderConfiguration {
        .init(song: song, lanes: RegionLanes(parts: []), rulerSections: song.tempoSections(until: song.timelineScrollEnd), parentIDs: [], regionTargets: [],
            edit: { _ in edited += 1 }, rename: { _, _, _ in }, delete: { _ in }, confirmDelete: { _ in }, seek: { _ in sought += 1 },
            move: { _ in moved += 1 }, movementLocked: locked)
    }
    header.configure(configuration(locked: false))
    header.project(scale: 10, viewport: CGRect(x: 0, y: 0, width: 700, height: 240), layoutWidth: 1000, displayScale: 2)
    let input = header.markerForTest(cue.id)!
    let oldDrag = input.drag
    oldDrag?(10, false)
    precondition(header.previewForTest != nil)
    header.configure(configuration(locked: true))
    precondition(header.previewForTest == nil, "Locking cancels an in-flight marker preview")
    oldDrag?(10, true)
    precondition(moved == 0 && header.previewForTest == nil, "A retained pre-lock gesture cannot commit")
    header.project(scale: 10, viewport: CGRect(x: 0, y: 0, width: 700, height: 240), layoutWidth: 1000, displayScale: 2)
    for marker in [cue, tempo] {
        let target = header.markerForTest(marker.id)!
        precondition(target.drag == nil, "Both ordinary and tempo flags lose movement targets")
        target.action?(); target.seek?()
    }
    precondition(edited == 2 && sought == 2, "Marker editors and cursor positioning remain available")
    header.configure(configuration(locked: false))
    header.project(scale: 10, viewport: CGRect(x: 0, y: 0, width: 700, height: 240), layoutWidth: 1000, displayScale: 2)
    header.markerForTest(cue.id)?.drag?(10, true)
    precondition(moved == 1, "Unlocking restores marker dragging")
    header.configure(nil)
    print("HEADER_MOVEMENT_LOCK_CANCELS_PREVIEW_RETAINS_EDIT_SEEK_UNLOCK_OK")
}
MainActor.assumeIsolated { testMovementLockCancelsMarkerPreviewAndKeepsEditors() }


@MainActor private func testDenseOrdinaryMarkerInputs() {
    let markers = (0..<10000).map {
        TimelineMarker(id: UUID(), name: "Section \($0)", position: Double($0) * 0.2, color: 0x40a050, section: true)
    }
    let song = Song(id: UUID(), name: "Dense ordinary markers", duration: 2000, bpm: 120,
        tracks: [], parts: [], markers: markers)
    let header = NativeTimelineHeaderView()
    var edited: UUID?, sought: UUID?
    header.configure(.init(song: song, lanes: RegionLanes(parts: []), rulerSections: song.tempoSections(until: song.timelineScrollEnd), parentIDs: [], regionTargets: [],
        edit: { edited = $0.id }, rename: { _, _, _ in }, delete: { _ in }, confirmDelete: { _ in }, seek: { sought = $0.id }, move: { _ in }))
    for scale: CGFloat in [1, 2, 4, 32, 128] {
        header.project(scale: scale, viewport: CGRect(x: 0, y: 0, width: 700, height: 240),
            layoutWidth: 500000, displayScale: 2)
        let drawn = Set(header.markersForTest.map { $0.0 })
        for marker in markers where marker.position * scale <= header.tileForTest.maxX {
            precondition(drawn.contains(marker.id), "Input clustering must not remove any visible stem or flag")
        }
        let active = markers.compactMap { marker -> (TimelineMarker, MarkerEditClickView)? in
            guard let view = header.markerForTest(marker.id), !view.clickBounds.isNull else { return nil }
            return (marker, view)
        }
        for marker in markers where marker.position * scale <= header.tileForTest.maxX {
            let x = marker.position * scale
            precondition(active.contains { $0.1.clickBounds.minX <= x && $0.1.clickBounds.maxX >= x },
                "Every visible collapsed stem keeps a clickable grip, including the first in each column")
        }
        precondition(active.count <= Int(ceil(header.tileForTest.width / 8)) + 3,
            "Dense ordinary marker input work stays bounded by usable screen columns")
        for (marker, view) in active {
            view.seek?(); view.action?()
            precondition(sought == marker.id && edited == marker.id, "Recycled targets always edit/seek their current marker")
        }
    }
    header.configure(nil)
    print("DENSE_ORDINARY_MARKERS_ALL_STEMS_EXACT_BOUNDED_INPUT_AND_CURRENT_COMMANDS_OK")
}
MainActor.assumeIsolated { testDenseOrdinaryMarkerInputs() }
