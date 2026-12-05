@MainActor private func axButtons(_ object: Any, depth: Int = 0) -> [any NSAccessibilityProtocol] {
    guard depth < 15, let ax = object as? any NSAccessibilityProtocol else { return [] }
    let own = ax.accessibilityRole() == .button ? [ax] : []
    return own + (ax.accessibilityChildren() ?? []).flatMap { axButtons($0, depth: depth + 1) }
}
@MainActor private func verifyAutomaticHeightLayout() {
    let fixture = FixtureWindow(candidate: true, kinds: Array(repeating: .standard, count: 47))
    fixture.window.orderFront(nil)
    fixture.settle()
    defer { fixture.window.close() }
    for height in [120.0,66,90,67,80,66,105,67,96,66,70,128,72] {
        fixture.state.height = height
        fixture.host.setFrameSize(CGSize(width: 248, height: 47 * height))
        // Only the normal run loop may present this resize. A manual layout,
        // display or bitmap capture would conceal the delayed-refresh bug.
        RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        let owners = descendants(fixture.host, of: TrackMixerNativeControlView.self)
        for row in owners where !row.isHidden {
            let frame = row.convert(row.bounds, to: fixture.host)
            let index = (frame.minY / height).rounded()
            expect(abs(frame.minY - index * height) <= 1 && abs(frame.height - height) <= 1,
                   "Row geometry lags resize to \(height): \(frame)")
            let title = descendants(row.controls, of: TrackDragTitleView.self).first!
            let titleFrame = title.convert(title.bounds, to: row)
            let y = max(0, height - MixerTrackIdentityLayout.height - 1)
            expect(abs(titleFrame.minY - y) <= 1,
                   "Native title lags resize to \(height): expected \(y), actual \(titleFrame), host \(row.controls.frame)")
            expect(titleFrame.minY >= 0 && titleFrame.maxY <= height + 1,
                   "Controls crossed the track boundary during resize")
            expect(row.meter.presentation == (height < TrackHeightGeometry.compactControlHeight ? .dot : .peakLabel),
                   "Compact rows use a signal indicator and expanded rows show the peak below the fader")
        }
    }
    print("MIXER_HEIGHT_AUTOMATIC_PRESENTATION_47_ROWS_NO_MANUAL_REDRAW_OK")
}
@MainActor private func verifyHeightModeTransition() {
    let fixture = FixtureWindow(candidate: true, kinds: Array(repeating: .standard, count: 47))
    fixture.window.orderFront(nil)
    defer { fixture.window.close() }
    fixture.change(68)
    let rows = descendants(fixture.host, of: TrackMixerNativeControlView.self)
    let snapshots = rows.map { $0.snapshot }
    var timings: [(height: Double, milliseconds: Double)] = []
    Counts.reset()
    for height in [66.0,66.1,72,80,110,66,66.1,72,140,66,68] {
        let start = ProcessInfo.processInfo.systemUptime
        fixture.change(height)
        timings.append((height, (ProcessInfo.processInfo.systemUptime - start) * 1000))
        for (row, snapshot) in zip(rows, snapshots) {
            expect(row.snapshot === snapshot,
                "Crossing fader visibility at \(height) must not replace row content")
        }
    }
    let row = rows.first!
    let title = descendants(row, of: TrackDragTitleView.self).first!
    let buttonHosts = descendants(row, of: TrackMixerControlHost.self)
    let fader = descendants(row, of: DirectVolumeSliderView.self).first { !$0.mini }!
    var previous: CGRect?
    for height in stride(from: 66.0, through: 51.0, by: -0.5) {
        fixture.change(height)
        let frame = title.convert(title.bounds, to: row)
        if let previous {
            expect(abs(frame.minX - previous.minX) <= 4 && abs(frame.minY - previous.minY) <= 4,
                   "The track title jumped across the compact control boundary at height \(height)")
        }
        expect(frame.minY >= 0 && frame.maxY <= height + 1, "The title escaped the resized track")
        let visible = buttonHosts.filter { !$0.isHiddenOrHasHiddenAncestor }
        expect(visible.count == 1, "Both control groups are visible at height \(height)")
        let group = visible[0]
        let buttons = group.convert(group.bounds, to: row)
        expect(group.superview?.alphaValue == 1, "The visible button group must accept normal clicks")
        expect(!frame.intersects(buttons), "Track title overlaps the active buttons at height \(height)")
        if !fader.isHiddenOrHasHiddenAncestor {
            let volume = fader.convert(fader.bounds, to: row)
            expect(!volume.intersects(buttons), "The track fader covers buttons at height \(height)")
        }
        previous = frame
    }
    expect(Counts.update == 0, "Height thresholds must only reposition retained controls")
    print("MIXER_FADER_BOUNDARIES_47_ROWS_ZERO_ROOT_UPDATES_OK timings=\(timings) layouts=\(Counts.slotLayouts)")
}
@MainActor private func verifyNativePanelInteraction(_ fixture: FixtureWindow) {
    let row = descendants(fixture.host, of: TrackMixerNativeControlView.self).first!
    let slider = descendants(row, of: DirectVolumeSliderView.self).first { !$0.mini }!
    let phase = descendants(row, of: TrackMixerNativePhaseButton.self).first!
    let mapping = descendants(row, of: MappingClickView.self).first!
    let span = slider.convert(slider.bounds, to: row)
    let polarity = phase.convert(phase.bounds, to: row)
    expect(abs(polarity.minX - span.maxX - 40) <= 1, "Removing the number must preserve the rail end relative to polarity")
    slider.doubleValue = -18
    expect(slider.toolTip == nil && slider.accessibilityValue() as? String == "-18.0 dB",
           "Only the live gain popup should report the fader value")
    let beforeReset = fixture.state.calls
    slider.resetToUnity()
    expect(slider.doubleValue == 0 && fixture.state.calls == beforeReset + 1,
           "Fader reset must still publish through the same callbacks")
    let point = mapping.convert(NSPoint(x: mapping.bounds.midX, y: mapping.bounds.midY), to: nil)
    let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 100,
        windowNumber: fixture.window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    let beforeMapping = fixture.state.calls
    expect(RightClickRouter.shared.handle(event) && fixture.state.calls == beforeMapping + 100,
           "Native volume must retain the real priority-based MIDI mapping route")
    fixture.state.enabled = false; fixture.settle()
    let disabledCalls = fixture.state.calls
    phase.performClick(nil)
    let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 101, windowNumber: fixture.window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124)!
    slider.keyDown(with: key)
    expect(!slider.isEnabled && !phase.isEnabled && mapping.isHidden && fixture.state.calls == disabledCalls,
           "Disabled native controls must reject changes and remove their mapping target")
    fixture.state.enabled = true; fixture.settle()
    print("NATIVE_PANEL_GAIN_RESET_PHASE_DISABLED_MAPPING_OK")
}

@MainActor private func verifyBehavior() {
    verifyFooterGainReadout()
    verifyFaderEdgesAtOneX()
    verifyFooterPanReadout()
    verifyLiveSidebarResize()
    let fixture = FixtureWindow(candidate: true, kinds: [.standard])
    fixture.change(80)
    verifyNativePanelInteraction(fixture)
    verifyGeometryKeepsNativeContent(fixture)
    verifyPeakResetInput(fixture)
    verifyClippedControlsSkipWork(fixture)
    let title = descendants(fixture.host, of: TrackDragTitleView.self).first!
    let faders = descendants(fixture.host, of: DirectVolumeSliderView.self)
    let original = faders.map(ObjectIdentifier.init)
    let originalTitle = ObjectIdentifier(title)
    let stateful = descendants(fixture.host, of: StatefulProbeView.self).first!
    let localStateIdentity = ObjectIdentifier(stateful)
    stateful.action?(); fixture.settle()
    expect(stateful.value == 1, "Initial stateful action failed")
    let sliders = faders.sorted { $0.mini && !$1.mini }
    let pan = sliders[0]
    let location = pan.convert(NSPoint(x: pan.bounds.maxX - 3, y: pan.bounds.midY), to: nil)
    let before = fixture.state.calls
    let down = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [], timestamp: 1, windowNumber: fixture.window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    let up = NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [], timestamp: 1.01, windowNumber: fixture.window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0)!
    pan.mouseDown(with: down)
    expect(pan.trackingPointer && fixture.window.firstResponder === pan, "Native fader must retain pointer/focus state")
    for height in [96.0,63.9,24,64.1,80] { fixture.change(height) }
    expect(descendants(fixture.host, of: DirectVolumeSliderView.self).map(ObjectIdentifier.init) == original, "Height changes recreated faders")
    expect(ObjectIdentifier(descendants(fixture.host, of: TrackDragTitleView.self).first!) == originalTitle, "Height changes recreated title/drag source")
    expect(pan.trackingPointer && fixture.window.firstResponder === pan, "Resizing lost an active pointer gesture/focus")
    pan.mouseUp(with: up)
    expect(!pan.trackingPointer && fixture.state.calls > before, "Fader action did not complete")
    let retained = descendants(fixture.host, of: StatefulProbeView.self).first!
    expect(ObjectIdentifier(retained) == localStateIdentity && retained.value == 1, "Local SwiftUI state did not survive resize")
    fixture.state.title = "Updated long name Árvore 木琴"
    fixture.state.value = -4
    fixture.state.actionStep = 7
    fixture.state.project = UUID(); fixture.state.track = UUID()
    fixture.settle()
    expect(title.title == fixture.state.title && title.track == fixture.state.track && title.project == fixture.state.project, "Recycled title kept old identity/content")
    for fader in faders { expect(fader.boundTrack == fixture.state.track && fader.boundProject == fixture.state.project, "Recycled fader kept old identity") }
    expect(faders.first(where: { !$0.mini })?.doubleValue == -4, "New volume was not delivered")
    let currentCalls = fixture.state.calls
    title.select?()
    expect(fixture.state.calls == currentCalls + 7, "A changed callback must replace the old action even when native controls are retained")
    let env = descendants(fixture.host, of: StatefulProbeView.self).first!
    expect(env.locale == "en" && env.enabled, "Initial environment missing")
    fixture.state.locale = "pt_BR"; fixture.state.enabled = false; fixture.settle()
    expect(env.locale == "pt_BR" && !env.enabled, "Nested hosting lost locale/isEnabled propagation")
    fixture.state.dark = false; fixture.state.smallControls = true; fixture.settle()
    expect(!env.dark && env.smallControls, "Nested hosting lost colorScheme/controlSize propagation")
    fixture.state.enabled = true; fixture.settle()
    let controls = descendants(fixture.host, of: TrackMixerNativeControlView.self).first!.controls
    let fxPoint = controls.convert(NSPoint(x: 113, y: 13), to: controls.superview)
    expect(controls.hitTest(fxPoint) != nil, "FX hit area disappeared")
    let baseline = FixtureWindow(candidate: false, kinds: [.standard]); baseline.change(80)
    let oldButtons = axButtons(baseline.host), buttons = axButtons(fixture.host)
    if oldButtons.isEmpty {
        let phase = descendants(fixture.host, of: TrackMixerNativePhaseButton.self).first!
        let calls = fixture.state.calls
        phase.performClick(nil)
        expect(fixture.state.calls == calls + 7, "Native phase must use the current action after row rebinding")
        print("SWIFTUI_AX_OFFSCREEN_UNAVAILABLE_IN_BASELINE; NATIVE_PHASE_ACTION_OK; app smoke required")
    } else {
        expect(buttons.count >= oldButtons.count, "Accessible controls were lost")
        let fx = buttons.first { $0.accessibilityLabel() == "FX" }
        expect(fx != nil, "FX accessibility button not found")
        let count = fixture.state.calls
        expect(fx!.accessibilityPerformPress(), "FX accessibility press rejected")
        fixture.settle()
        expect(fixture.state.calls > count, "FX press did not reach current callback")
    }
    baseline.window.close()
    print("NATIVE_ROW_BEHAVIOR_OK actions rebind state focus locale disabled hit-area")
    fixture.window.close()
}
@MainActor private func verifyCompactButtonHeight() {
    let fixture = FixtureWindow(candidate: true, kinds: [.standard])
    let row = descendants(fixture.host, of: TrackMixerNativeControlView.self).first!
    let hosts = descendants(row, of: TrackMixerControlHost.self)
    for height: CGFloat in [52, 50, 29, 23, 22, 21, 18, 21, 22, 23, 29, 50, 52] {
        fixture.change(height)
        let active = hosts.first { !$0.isHidden && !$0.isHiddenOrHasHiddenAncestor }!
        let rect = active.convert(active.bounds, to: row)
        expect(abs(rect.height - min(22, height)) < 0.01 && abs(rect.minY - min(4, max(0, (height - rect.height) / 2))) < 0.01,
               "Compact buttons fill rows at 18–22 points and stay at the top of taller rows")
        expect(abs(active.bounds.width - rect.width) < 0.01 && abs(active.bounds.height - rect.height) < 0.01,
               "The compact button host must lay out at the same scale used for mouse input")
    }
    fixture.window.close()
    print("COMPACT_BUTTON_HEIGHT_OK 18–22 full height, 23–52 top-aligned")
}
@MainActor private func verifyLiveSidebarResize() {
    let fixture = FixtureWindow(candidate: true, kinds: [.standard])
    fixture.change(80)
    let row = descendants(fixture.host, of: TrackMixerNativeControlView.self).first!
    let original = row.snapshot
    let hosts = descendants(row, of: TrackMixerControlHost.self)
    let title = descendants(row, of: TrackDragTitleView.self).first!
    let stateful = descendants(row, of: StatefulProbeView.self).first!
    let activity = NativeSidebarResizeActivity.shared
    activity.begin(owner: fixture.host)
    Counts.reset()
    for width in [260.0,280,310,248] { fixture.change(80, width: width) }
    expect(row.snapshot === original && Counts.update == 0 && Counts.slotLayouts == 0,
           "A lateral drag must reposition retained buttons without rebuilding their unchanged layout")
    fixture.state.title = "Updated during sidebar drag"
    fixture.state.locale = "pt_BR"; fixture.state.enabled = false
    fixture.settle()
    expect(title.title == fixture.state.title && stateful.locale == "pt_BR" && !stateful.enabled,
           "Content and environment changes must reach controls during a sidebar drag")
    expect(Counts.slotLayouts > 0, "Changed controls must lay out during a sidebar drag")
    fixture.state.enabled = true; fixture.settle()
    let value = stateful.value
    stateful.action?()
    fixture.change(24); fixture.change(80)
    expect(descendants(row, of: TrackDragTitleView.self).first === title,
           "Height mode changes during a lateral drag must retain the title")
    row.isHidden = true; fixture.settle(); row.isHidden = false; fixture.settle()
    expect(hosts.allSatisfy { $0.window === fixture.window },
           "Returning controls must reattach while a divider is still active")
    for host in hosts { host.needsLayout = true; host.layoutSubtreeIfNeeded() }
    Counts.reset()
    activity.end(owner: fixture.host)
    fixture.settle()
    expect(Counts.slotLayouts > 0 && stateful.value == value + 1,
           "Releasing a divider must flush deferred layout and local SwiftUI state")
    activity.begin(owner: fixture.host)
    for host in hosts { host.needsLayout = true; host.layoutSubtreeIfNeeded() }
    Counts.reset()
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: fixture.window)
    fixture.settle()
    expect(Counts.slotLayouts > 0, "Losing the active window must finish pending divider layout")
    fixture.window.close()
    print("SIDEBAR_DRAG_RETAINS_BUTTON_LAYOUT_UPDATES_CONTENT_ENVIRONMENT_AND_FLUSHES_ON_RELEASE_OK")
}
@MainActor private func verifyClippedControlsSkipWork(_ fixture: FixtureWindow) {
    let row = descendants(fixture.host, of: TrackMixerNativeControlView.self).first!
    let controls = row.controls
    let title = descendants(controls, of: TrackDragTitleView.self).first!
    let snapshot = row.snapshot
    let outside = NSPoint(x: controls.frame.maxX + 10, y: controls.frame.midY)
    controls.needsLayout = true
    Counts.reset()
    expect(controls.hitTest(outside) == nil && Counts.slotLayouts == 0,
           "Input outside a control host must not enter SwiftUI layout")
    row.isHidden = true
    controls.layout()
    expect(Counts.slotLayouts == 0, "Hidden row controls must defer SwiftUI layout")
    expect(controls.hitTest(NSPoint(x: controls.frame.midX, y: controls.frame.midY)) == nil,
           "Hidden controls must not claim input")
    row.isHidden = false
    fixture.settle()
    expect(Counts.slotLayouts > 0 && row.snapshot === snapshot,
           "Returning rows must lay out their retained controls")
    expect(descendants(controls, of: TrackDragTitleView.self).contains { $0 === title },
           "Returning rows must preserve control identity")
    expect(controls.hitTest(controls.convert(NSPoint(x: 113, y: 13), to: controls.superview)) != nil,
           "Returning rows must expose their controls without an extra scroll")
    print("NATIVE_ROW_CLIPPED_INPUT_AND_HIDDEN_LAYOUT_SKIPPED_VISIBLE_CONTROLS_RESTORED_OK")
}
@MainActor private func verifyGeometryKeepsNativeContent(_ fixture: FixtureWindow) {
    let row = descendants(fixture.host, of: TrackMixerNativeControlView.self).first!
    let original = row.snapshot
    Counts.reset()
    for index in 0..<24 {
        fixture.change(index % 2 == 0 ? 80 : 96, width: 248 + CGFloat(index * 3))
        expect(row.snapshot === original, "Geometry-only changes must not replace the three hosted control roots")
    }
    fixture.state.layoutNoise += 1; fixture.settle()
    expect(row.snapshot === original && Counts.update == 0,
        "An unrelated environment/placement change must not rebuild native row content (updates: \(Counts.update))")
    fixture.change(80)
    print("NATIVE_ROW_RESIZE_AND_UNRELATED_ENVIRONMENT_ZERO_ROOT_REPLACEMENTS_OK")
}
@MainActor private func verifyFooterGainReadout() {
    let project = UUID(), track = UUID(), linked = UUID()
    let window = NSWindow(contentRect: NSRect(x: 300, y: 300, width: 160, height: 100), styleMask: [], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let root = NSView(frame: NSRect(x: 0, y: 0, width: 160, height: 100))
    window.contentView = root
    let fader = DirectVolumeSliderView(frame: NSRect(x: 0, y: 0, width: 27, height: 100))
    let own = FooterMixerGainLabel(frame: NSRect(x: 30, y: 40, width: 50, height: 12))
    let grouped = FooterMixerGainLabel(frame: NSRect(x: 90, y: 40, width: 50, height: 12))
    root.addSubview(fader); root.addSubview(own); root.addSubview(grouped)
    window.orderFront(nil)
    defer { window.close() }
    fader.rebind(project: project, track: track)
    own.bind(identity: TrackControlIdentity(project: project, track: track), gain: 1)
    grouped.bind(identity: TrackControlIdentity(project: project, track: linked), gain: 1)
    expect(own.stringValue == "+0.0 dB", "Footer gain reports the fader's unity value, not the held audio peak")
    fader.doubleValue = -12
    fader.groupValues = { [track: pow(10, -12.0 / 20), linked: pow(10, -18.0 / 20)] }
    VolumeDoubleClickRouter.shared.mirror(fader)
    expect(own.stringValue == "-12.0 dB" && grouped.stringValue == "-18.0 dB", "Both touched and grouped faders update gain labels during the native gesture")
    own.bind(identity: TrackControlIdentity(project: project, track: track), gain: 1)
    expect(own.stringValue == "-12.0 dB", "An unrelated row refresh cannot replace the current drag with the old model gain")
    fader.mini = true; fader.doubleValue = 0.5
    VolumeDoubleClickRouter.shared.mirror(fader)
    expect(own.stringValue == "-12.0 dB", "Pan gestures never overwrite the footer gain value")
    fader.mini = false; fader.doubleValue = -60; fader.groupValues = { [track: 0] }
    VolumeDoubleClickRouter.shared.mirror(fader)
    expect(own.stringValue == "−∞ dB", "A fully closed fader displays minus infinity")
    fader.groupValues = nil; fader.resetToUnity()
    expect(own.stringValue == "+0.0 dB", "Double-click reset restores the displayed fader gain immediately")
    own.bind(identity: TrackControlIdentity(project: UUID(), track: track), gain: pow(10, 6.0 / 20))
    fader.doubleValue = -9; VolumeDoubleClickRouter.shared.mirror(fader)
    expect(own.stringValue == "+6.0 dB", "A recycled label cannot receive edits from the previous project")
    expect(own.frame.size == NSSize(width: 50, height: 12) && own.hitTest(NSPoint(x: 40, y: 50)) == nil,
        "The gain readout fits above the fader in the pan column and lets empty-space track dragging pass through")
    print("FOOTER_FADER_DB_BELOW_PAN_LIVE_GROUP_PAN_RESET_REBIND_AND_COMPACT_GEOMETRY_OK")
}
@MainActor private func verifyFaderEdgesAtOneX() {
    func render(width: Int, height: Int, vertical: Bool, value: Double) -> NSBitmapImageRep {
        let fader = DirectVolumeSliderView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        fader.vertical = vertical
        fader.doubleValue = value
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        fader.layoutSubtreeIfNeeded()
        fader.updateFaderLayers()
        fader.layer?.render(in: context)
        NSGraphicsContext.restoreGraphicsState()
        return NSBitmapImageRep(cgImage: context.makeImage()!)
    }
    let horizontal = render(width: 200, height: 27, vertical: false, value: -24)
    func hasSoftEdge(x: Range<Int>, y: Range<Int>) -> Bool {
        x.contains { column in y.contains { row in
            let alpha = horizontal.colorAt(x: column, y: row)!.alphaComponent
            return alpha > 0.05 && alpha < 0.95
        } }
    }
    expect(hasSoftEdge(x: 8..<15, y: 5..<12), "The rounded rail has partial pixel coverage at 1×")
    expect(hasSoftEdge(x: 95..<100, y: 3..<6), "The fader cap has partial pixel coverage at 1×")
    let vertical = render(width: 27, height: 100, vertical: true, value: 0)
    func brightness(_ row: Int) -> CGFloat {
        vertical.colorAt(x: 13, y: row)!.usingColorSpace(.sRGB)!.redComponent
    }
    expect(brightness(22) > 0.35 && abs(brightness(77) - 36.0 / 255) < 0.1, "The 1× fader draws a graphite rail and the cap at the correct end")
    print("FADER_ONE_X_SMOOTH_RAIL_AND_CAP_WITH_CORRECT_VERTICAL_POSITION_OK")
}
@MainActor private func verifyFooterPanReadout() {
    let project = UUID(), track = UUID(), partner = UUID(), selected = UUID()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 60), styleMask: [], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let root = NSView(frame: window.contentLayoutRect); window.contentView = root
    let knob = DirectVolumeSliderView(frame: NSRect(x: 0, y: 20, width: 24, height: 24))
    knob.mini = true; knob.rotary = true; knob.minValue = -1; knob.maxValue = 1
    knob.rebind(project: project, track: track); knob.linkedTrack = partner
    let labels = [track, partner, selected].enumerated().map { index, id in
        let label = FooterMixerPanLabel(frame: NSRect(x: index * 60, y: 0, width: 50, height: 10))
        label.bind(identity: TrackControlIdentity(project: project, track: id), pan: 0)
        root.addSubview(label); return label
    }
    labels[1].linkedTrack = track; root.addSubview(knob); window.orderFront(nil)
    defer { window.close() }
    expect(labels.allSatisfy { $0.stringValue == "Center" }, "Centered knobs display Center")
    knob.doubleValue = -0.25; VolumeDoubleClickRouter.shared.mirror(knob)
    expect(labels[0].stringValue == "25%L" && labels[1].stringValue == "25%R", "Linked pan labels must show opposite directions during the drag")
    knob.groupValues = { [track: 0.5, partner: -0.5, selected: 1] }
    knob.doubleValue = 0.5; VolumeDoubleClickRouter.shared.mirror(knob)
    expect(labels.map(\.stringValue) == ["50%R", "50%L", "100%R"], "Each selected track shows its actual pan, preserving offsets and clamps")
    labels[0].bind(identity: TrackControlIdentity(project: project, track: track), pan: 0)
    expect(labels[0].stringValue == "50%R", "An unchanged model cannot overwrite the live gesture value")
    knob.mini = false; knob.doubleValue = -12; VolumeDoubleClickRouter.shared.mirror(knob)
    expect(labels[0].stringValue == "50%R", "Volume updates must not overwrite pan labels")
    knob.mini = true; knob.groupValues = nil; knob.resetToUnity()
    expect(labels[0].stringValue == "Center" && labels[1].stringValue == "Center", "Double-click pan reset updates both linked labels immediately")
    labels[0].bind(identity: TrackControlIdentity(project: UUID(), track: track), pan: -1)
    knob.doubleValue = 0.75; VolumeDoubleClickRouter.shared.mirror(knob)
    expect(labels[0].stringValue == "100%L", "Recycled labels reject gestures from the old project")
    expect(labels[0].frame.size == NSSize(width: 50, height: 10) && labels[0].hitTest(.zero) == nil,
           "Pan text keeps the knob layout and lets selection/dragging pass through")
    print("FOOTER_PAN_VALUE_LIVE_LINKED_GROUP_GAIN_ISOLATION_RESET_REBIND_OK")
}
@MainActor private func verifyPeakResetInput(_ fixture: FixtureWindow) {
    fixture.window.orderFront(nil); fixture.settle()
    let row = descendants(fixture.host, of: TrackMixerNativeControlView.self).first!
    let meter = descendants(fixture.host, of: NativeVerticalTrackMeterView.self).first!
    fixture.state.meter.update(peak: 1.25, elapsed: 0.05)
    fixture.settle(); meter.refreshVisibleDrawing()
    let peak = meter.layer!.sublayers!.first { $0.name == "meter-peak" }!
    expect(!peak.isHidden && peak.frame.width > 0 && peak.frame.height > 0, "Peak number must reserve a visible input rectangle")
    let peakPoint = meter.convert(NSPoint(x: peak.frame.midX, y: peak.frame.midY), to: nil)
    expect(row.hitTestTimelineControl(atWindowPoint: peakPoint) === meter, "Timeline control shortcut must route the peak number to its native meter")
    expect(row.hitTest(row.superview!.convert(peakPoint, from: nil)) === meter,
        "The ordinary native route must reach the peak even underneath the full-width controls host")
    expect(meter.bounds.contains(peak.frame) && peak.backgroundColor == NSColor.black.cgColor,
        "The clipped level must fit inside the peak display on a tight black background")
    let text = (peak as! CATextLayer).string as! NSAttributedString
    expect(peak.frame.width <= ceil(text.size().width) + 4,
           "Clipping background must fit only the peak number")
    expect((text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor) == NSColor.red,
           "Clipping number must be red")
    let bar = meter.layer!.sublayers!.first { $0.name == "meter-background-0" }!
    let barPoint = meter.convert(NSPoint(x: 2, y: bar.frame.midY), to: nil)
    // The peak follows the fader height and can cross the meter's midpoint.
    // Probe the actual empty area above its current frame, not a fixed y that
    // becomes the intentional reset target when the row height changes.
    let blankScalePoint = NSPoint(x: meter.bounds.maxX - 2, y: (peak.frame.maxY + meter.bounds.maxY) / 2)
    expect(!peak.frame.contains(blankScalePoint), "Blank-space probe must avoid the current peak label")
    let scalePoint = meter.convert(blankScalePoint, to: nil)
    for point in [barPoint, scalePoint] {
        expect(row.hitTestTimelineControl(atWindowPoint: point) == nil, "The meter bars and scale must remain available for selecting and dragging the track")
        expect(row.meter.hitTest(row.convert(point, from: nil)) == nil, "The meter hosting view cannot intercept blank meter space")
    }
    expect(fixture.state.meter.peakHold.decibels != nil, "Fixture must record an actual held peak")
    let event = NSEvent.mouseEvent(with: .leftMouseDown, location: peakPoint, modifierFlags: [], timestamp: 1,
        windowNumber: fixture.window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    row.hitTestTimelineControl(atWindowPoint: peakPoint)!.mouseDown(with: event)
    expect(fixture.state.meter.peakHold.decibels == nil, "Clicking the held peak must reset the actual meter model")
    expect(row.hitTestTimelineControl(atWindowPoint: peakPoint) == nil, "An empty peak readout releases its rectangle for track selection")
    fixture.state.meter.update(peak: 1.25, elapsed: 0.05)
    fixture.settle(); meter.refreshVisibleDrawing()
    expect(row.hitTestTimelineControl(atWindowPoint: peakPoint) === meter, "The next peak restores its reset target in the retained meter")
    fixture.change(36)
    expect(row.hitTestTimelineControl(atWindowPoint: peakPoint) == nil, "Collapsed rows cannot retain a hidden peak hit target")
    fixture.change(80)
    print("NATIVE_ROW_PEAK_RESET_ONLY_NUMBER_HIT_AREA_BARS_PASS_THROUGH_AND_COLLAPSED_GUARD_OK")
}
private final class StatefulProbeView: NSView {
    var value = 0; var locale = ""; var enabled = false; var action: (() -> Void)?
    var dark = true; var smallControls = false
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
private struct StatefulProbe: NSViewRepresentable {
    @Binding var value: Int
    @Environment(\.locale) var locale
    @Environment(\.isEnabled) var enabled
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.controlSize) var controlSize
    func makeNSView(context: Context) -> StatefulProbeView { StatefulProbeView() }
    func updateNSView(_ view: StatefulProbeView, context: Context) {
        view.value=value;view.locale=locale.identifier;view.enabled=enabled;view.action={value += 1}
        view.dark = colorScheme == .dark; view.smallControls = controlSize == .small
    }
}
private struct StatefulControl: View {
    @State private var value=0
    var body: some View { StatefulProbe(value: $value).frame(width:1,height:1).allowsHitTesting(false) }
}

private func expect(_ ok: Bool, _ message: @autoclosure () -> String) { if !ok { FileHandle.standardError.write(Data((message()+"\n").utf8)); exit(1) } }
private enum Kind: String, CaseIterable { case standard, click, timecode, video, teleprompter }
private struct FixtureLayoutKey: EnvironmentKey { static let defaultValue = CGRect.zero }
private extension EnvironmentValues {
    var fixtureLayout: CGRect {
        get { self[FixtureLayoutKey.self] }
        set { self[FixtureLayoutKey.self] = newValue }
    }
}
@MainActor private final class FixtureState: ObservableObject {
    @Published var height: CGFloat = 64
    @Published var width: CGFloat = 248
    @Published var title = "08 · Árvore 木琴 / Stereo synth long track name"
    @Published var enabled = true
    @Published var value = -10.0
    @Published var actionStep = 1
    @Published var layoutNoise = 0
    @Published var dark = true
    @Published var smallControls = false
    var calls = 0
    @Published var project = UUID()
    @Published var track = UUID()
    @Published var locale = "en"
    let meter = TrackMeterLevel()
    let drag = TrackReorderState()
}
private struct TestDrop: DropDelegate { let height: CGFloat; func performDrop(info: DropInfo) -> Bool { false } }
private struct FixtureRow: View, Equatable {
    let candidate: Bool
    let kind: Kind
    let state: FixtureState
    let title: String
    let value: Double
    let actionStep: Int
    let project: UUID
    let track: UUID
    let compactHeight: Bool
    let minimalHeight: Bool
    static func == (lhs: Self, rhs: Self) -> Bool {
        productionHeightModesEqual(.init(compactHeight: lhs.compactHeight, minimalHeight: lhs.minimalHeight),
                                   .init(compactHeight: rhs.compactHeight, minimalHeight: rhs.minimalHeight)) &&
        lhs.candidate == rhs.candidate && lhs.kind == rhs.kind && lhs.state === rhs.state && lhs.title == rhs.title && lhs.value == rhs.value && lhs.actionStep == rhs.actionStep && lhs.project == rhs.project && lhs.track == rhs.track
    }
    private var lowerTitle: Bool { kind != .teleprompter }
    private var meter: some View { VerticalTrackMeter(meter: state.meter, showScale: true, peakOnly: true).clipped() }
    private var buttons: some View {
            TrackMixerButtonsContainer(standard: kind == .standard, showsFader: true) {
                if kind == .standard {
                    Button("Patch") { state.calls += 1 }.frame(width: 34).jarasPlaced(at: 0)
                    Button("Env") { state.calls += 1 }.frame(width: 28).jarasPlaced(at: 1)
                    Button("FX") { state.calls += 1 }.frame(width: 22).jarasPlaced(at: 2)
                    Button("REC") { state.calls += 1 }.contextMenu { Button("Mono") {} ; Button("Stereo") {} ; Button("MIDI") {} }.jarasPlaced(at: 3)
                    DirectVolumeSlider(identity: .init(project: project, track: track), value: 0, minimum: -1, maximum: 1, mini: true, changed: { _ in state.calls += 1 }, editingChanged: { _,_ in }).frame(width: 42, height: 24).clipped().jarasPlaced(at: 4)
                } else if kind == .click {
                    Button("Insert") { state.calls += 1 }.buttonStyle(CompactTrackButtonStyle(width: 47)).fixedSize(horizontal: true, vertical: false)
                } else {
                    HStack(spacing: 3) {
                        if kind == .timecode { Button { state.calls += 1 } label: { Image(systemName: "gearshape") }; Button("MTC") {}; Button("LTC") {} }
                        else { Button(kind == .video ? "Add media" : "Add text") { state.calls += 1 } }
                    }.buttonStyle(TrackControlButtonStyle()).fixedSize()
                }
                Button("M") { state.calls += 1 }.frame(width: 22).jarasPlaced(at: 5)
                Button("S") { state.calls += 1 }.frame(width: 22).jarasPlaced(at: 6)
            }.buttonStyle(CompactTrackButtonStyle()).background { if CommandLine.arguments.contains("--behavior") { StatefulControl() } }.clipped().modifier(LegacyControlsWidth())
    }
    private var volumeSlider: DirectVolumeSlider { DirectVolumeSlider(identity: .init(project: project, track: track), value: value, changed: { _ in state.calls += 1 }, editingChanged: { _,_ in }) }
    private var phase: some View { Button("Ø") { state.calls += 1 }.frame(width:20,height:20) }
    private var volume: some View {
        HStack(spacing:3) {
            Text("+0.0").font(.system(size:9)).frame(width:34,alignment:.leading)
            volumeSlider.frame(height:20).frame(maxWidth:.infinity)
            phase
        }.frame(height:20).padding(.horizontal,4)
    }
    private var nativePanel: TrackMixerNativePanelContent {
        TrackMixerNativePanelContent(
            title: TrackDragTitle(title:title,foreground:0xffffff,project:project,track:track,state:state.drag,select:{state.calls += actionStep}),
            slider:volumeSlider,buttons:AnyView(buttons),compactButtons:AnyView(buttons),
            compactButtonsWidth:47,allowsCompactHeight:true,fullHeightCompactButtons:true,phase:TrackMixerNativePhase(inverted:false,action:{state.calls += actionStep}),
            showsVolume:true,expandedButtonsWidth:210,mapVolume:{state.calls += 100})
    }
    @ViewBuilder private func controls(split: Bool) -> some View {
        TrackMixerContinuousContainer(meterWidth: 52, standard: kind == .standard, lowerTitle: lowerTitle) {
            Group { if split { Color.clear } else { meter } }.jarasPlaced(at: 0)
            Color.clear.jarasPlaced(at: 1)
            TrackDragTitle(title: title, foreground: 0xffffff, project: project, track: track, state: state.drag, select: { state.calls += actionStep }).jarasPlaced(at: 2)
            buttons.jarasPlaced(at: 3)
            Group { if lowerTitle { volume } else { Color.clear } }.clipped().jarasPlaced(at: 4)
            Image(systemName: "folder.fill").font(.system(size: 11)).foregroundStyle(Color.green).allowsHitTesting(false).jarasPlaced(at: 5)
            Group { if kind == .teleprompter { Button("Add media") { state.calls += 1 }.buttonStyle(TrackControlButtonStyle()) } else { Color.clear } }.clipped().jarasPlaced(at: 6)
        }
    }
    var body: some View {
        Group {
            if candidate { NativeTrackMixerControls(track: track, meterWidth: 52, standard: kind == .standard, meter: state.meter, hasFaderRail: true, hasAudioMeter: true, controls: { controls(split: true) }, nativePanel: kind == .standard && !CommandLine.arguments.contains("--retained") ? nativePanel : nil) }
            else { controls(split: false) }
        }.frame(maxHeight: .infinity).clipped()
         .background { HStack(spacing: 0) { Color(red: 0.12, green: 0.2, blue: 0.16).opacity(0.5) }.allowsHitTesting(false) }
         .overlay { Rectangle().stroke(.white.opacity(0.65), lineWidth: 1).allowsHitTesting(false) }
         .overlay(alignment: .bottom) { Rectangle().fill(Color.gray).frame(height: 1).allowsHitTesting(false) }
         .background { GeometryReader { geometry in Color.clear.onDrop(of: [UTType.text], delegate: TestDrop(height: geometry.size.height)) } }
    }
}
private struct Fixture: View {
    @ObservedObject var state: FixtureState
    let candidate: Bool
    let kinds: [Kind]
    var body: some View {
        TimelineTrackRowsContainer(width: state.width, height: max(795, CGFloat(kinds.count) * state.height), top: 0, offsets: kinds.indices.map { CGFloat($0) * state.height }, rowHeights: kinds.map { _ in state.height }) {
            ForEach(kinds.indices, id: \.self) { index in
                FixtureRow(candidate: candidate, kind: kinds[index], state: state, title: state.title, value: state.value, actionStep: state.actionStep, project: state.project, track: state.track, compactHeight: state.height < 64, minimalHeight: state.height < 56).equatable().frame(height: state.height).clipped().jarasPlaced(at: index)
            }
        }.frame(width: state.width, height: max(795, CGFloat(kinds.count) * state.height), alignment: .topLeading)
         .environment(\.locale, Locale(identifier: state.locale))
         .environment(\.colorScheme, state.dark ? .dark : .light)
         .environment(\.controlSize, state.smallControls ? .small : .regular)
         .environment(\.fixtureLayout, CGRect(x: CGFloat(state.layoutNoise), y: 0, width: state.width, height: state.height))
         .disabled(!state.enabled)
    }
}
@MainActor private final class FixtureWindow {
    let state = FixtureState()
    let count: Int
    let window: NSWindow
    let host: NSHostingView<Fixture>
    init(candidate: Bool, kinds: [Kind]) {
        count = kinds.count
        host = NSHostingView(rootView: Fixture(state: state, candidate: candidate, kinds: kinds))
        if #available(macOS 13, *) { host.sizingOptions = [] }
        if #available(macOS 13.3, *) { host.safeAreaRegions = [] }
        window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 248, height: 795), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 248, height: 795))
        scroll.hasHorizontalScroller = false; scroll.hasVerticalScroller = false
        host.frame = NSRect(x: 0, y: 0, width: 248, height: CGFloat(kinds.count) * 64)
        scroll.documentView = host
        window.contentView = scroll
        settle()
    }
    func settle() {
        host.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        host.layoutSubtreeIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
    }
    func change(_ height: CGFloat, width: CGFloat = 248) { state.height = height; state.width = width; host.setFrameSize(NSSize(width: width, height: max(795, CGFloat(count) * height))); settle() }
}
private func descendants<T: NSView>(_ view: NSView, of type: T.Type) -> [T] { (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants($0, of: type) } }
@MainActor private func frames(_ fixture: FixtureWindow) -> [String: [CGRect]] {
    ["title": descendants(fixture.host, of: TrackDragTitleView.self).map { $0.convert($0.bounds, to: fixture.host) },
     "slider": descendants(fixture.host, of: DirectVolumeSliderView.self).map { $0.convert($0.bounds, to: fixture.host) },
     "meter": descendants(fixture.host, of: NativeVerticalTrackMeterView.self).map { $0.convert($0.bounds, to: fixture.host) }]
}
@MainActor private func run() {
_ = NSApplication.shared
if CommandLine.arguments.contains("--teleprompter-fader") {
    let fixture = FixtureWindow(candidate: true, kinds: [.standard])
    defer { fixture.window.close() }
    fixture.change(96, width: 320)
    guard let template = descendants(fixture.host, of: TrackMixerNativeControlView.self).first?.snapshot?.panel else {
        fatalError("Missing native track controls")
    }
    let panel = TrackMixerNativePanelContent(title: template.title, slider: template.slider,
        buttons: template.buttons, compactButtons: template.compactButtons, compactButtonsWidth: 172,
        allowsCompactHeight: true, phase: nil, showsVolume: true, expandedButtonsWidth: 200, isTeleprompter: true)
    let view = TrackMixerNativePanelView()
    for height: CGFloat in [96, 78, 64, 48, 47, 24, 48, 78] {
        view.frame = CGRect(x: 0, y: 0, width: 320, height: height)
        view.update(panel, meterWidth: 12, enabled: true)
        view.layoutSubtreeIfNeeded()
        let rail = descendants(view, of: DirectVolumeSliderView.self).first { !$0.mini }!
        expect(rail.isHiddenOrHasHiddenAncestor == (height < 48), "Wrong fader visibility after resize")
        if height >= 48 {
            let buttons = descendants(view, of: TrackMixerControlHost.self).first { !$0.isHiddenOrHasHiddenAncestor }!
            let frame = view.convert(rail.bounds, from: rail)
            let controls = view.convert(buttons.bounds, from: buttons)
            expect(frame.minY == controls.maxY + 6 && frame.maxY <= height - 2,
                   "Teleprompter fader must clear the buttons and stay in the row")
        }
    }
    print("TELEPROMPTER_TRACK_FADER_FRAMES_AND_SHRINK_EXPAND_OK")
} else if CommandLine.arguments.contains("--track-two-control-rows") {
    let fixture = FixtureWindow(candidate: true, kinds: [.standard])
    defer { fixture.window.close() }
    fixture.change(100, width: 336)
    guard let row = descendants(fixture.host, of: TrackMixerNativeControlView.self).first,
          var panel = row.snapshot?.panel else { fatalError("Missing track panel") }
    panel.separatesPan = true
    let view = TrackMixerNativePanelView()
    for width: CGFloat in [248, 336, 420] {
        for height: CGFloat in [78, 77, 60, 47, 41, 40, 30, 18, 40, 41, 77, 78] {
            view.frame = CGRect(x: 0, y: 0, width: width, height: height)
            panel.topPan = AnyView(Text("Pan"))
            view.update(panel, meterWidth: 52, enabled: true)
            view.layoutSubtreeIfNeeded()
            let rail = descendants(view, of: DirectVolumeSliderView.self).first { !$0.mini }!
            let inline = MixerTrackIdentityLayout.iconIsInline(rowHeight: height, canEnlarge: true)
            expect(rail.isHiddenOrHasHiddenAncestor == inline, "Fader visibility must follow the icon on shrink and expand")
            if height < TrackHeightGeometry.compactControlHeight && !inline {
                let fader = rail.convert(rail.bounds, to: view)
                let icon = MixerTrackIdentityLayout.iconFrame(in: view.bounds.size, controlsBottom: 0, canEnlarge: true)
                let hosts = descendants(view, of: TrackMixerControlHost.self).filter { !$0.isHiddenOrHasHiddenAncestor }
                expect(hosts.count == 1, "Only the M/S button group may remain next to the fader")
                let buttons = hosts[0].convert(hosts[0].bounds, to: view)
                expect(fader.width >= 80 && fader.minX > icon.maxX && fader.maxX < buttons.minX,
                       "Compact fader, icon, and buttons must have separate hit areas")
            }
        }
        for height: CGFloat in [78, 96, 200] {
            for preset in [false, true] {
                panel.compactComponents = preset
                for showPan in [true, false] {
                    panel.topPan = showPan ? AnyView(Text("Pan")) : nil
                    view.frame = CGRect(x: 0, y: 0, width: width, height: height)
                    view.update(panel, meterWidth: 52, enabled: true)
                    view.layoutSubtreeIfNeeded()
                    let layout = panel.controlLayout(in: view.bounds, meterWidth: 52).frames
                    let rail = descendants(view, of: DirectVolumeSliderView.self).first { !$0.mini }!
                    let fader = rail.convert(rail.bounds, to: view)
                    let pan = panel.panFrame(in: layout[4])
                    expect(!rail.isHiddenOrHasHiddenAncestor && fader.minY == 4 && fader.maxY < layout[3].minY,
                           "Fader must be on the first row above the buttons")
                    expect(layout[3].maxX == width - 4 && fader.maxX == (showPan ? pan.minX - 3 : width - 4),
                           "Both rows must align right, including with a component preset")
                    expect(!showPan || (pan.midY == fader.midY && pan.maxX == width - 4), "Pan must sit next to the fader")
                    expect(panel.phaseFrame(in: layout[4]).maxX < fader.minX, "Polarity must have its own hit area")
                }
            }
        }
    }
    print("TRACK_TWO_CONTROL_ROWS_OK")
} else if CommandLine.arguments.contains("--track-volume-tooltip") {
    let fixture = FixtureWindow(candidate: true, kinds: [.standard])
    fixture.change(90, width: 336); fixture.window.orderFront(nil); fixture.settle()
    verifyNativePanelInteraction(fixture)
    expect(mixerVolumeTooltip(-60) == "Volume −∞ dB" && mixerVolumeTooltip(6).hasPrefix("Volume +6"),
           "The tooltip must identify the live gain including silence and gain above unity")
    let screen = CGRect(x: -1440, y: 80, width: 1440, height: 800)
    let fader = CGRect(x: -1200, y: 460, width: 184, height: 20)
    let tip = CompactTrackValueTooltip.frame(for: fader, width: 96, on: screen, isVolume: true)
    expect(tip.midX == fader.midX && tip.maxY == fader.minY - 4,
           "The volume tooltip must sit directly under the center of the fader")
    let edgeFader = CGRect(x: -24, y: screen.minY + 4, width: 20, height: 16)
    let edgeTip = CompactTrackValueTooltip.frame(for: edgeFader, width: 96, on: screen, isVolume: true)
    expect(edgeTip.minY == edgeFader.maxY + 4 && edgeTip.maxX == screen.maxX - 4,
           "The tooltip must flip above the fader and stay on its display at the bottom corner")
    fixture.window.close()
} else if CommandLine.arguments.contains("--compact-button-height") { verifyCompactButtonHeight() } else if CommandLine.arguments.contains("--fader-one-x") {
    verifyFaderEdgesAtOneX()
} else if CommandLine.arguments.contains("--automatic-height") { verifyAutomaticHeightLayout() } else if CommandLine.arguments.contains("--mode-transition") { verifyHeightModeTransition() } else if CommandLine.arguments.contains("--behavior") { verifyBehavior() } else if CommandLine.arguments.contains("--geometry") {
    for kind in Kind.allCases {
        let baseline = FixtureWindow(candidate: false, kinds: [kind])
        let candidate = FixtureWindow(candidate: true, kinds: [kind])
        baseline.window.orderFront(nil)
        candidate.window.orderFront(nil)
        for width in [160.0,248,336,420] {
        baseline.window.setContentSize(NSSize(width: width, height: 795))
        candidate.window.setContentSize(NSSize(width: width, height: 795))
        for height in [24.0,36,40,48,55.9,56,63.9,64,64.1,80,120,240] {
            baseline.change(height, width: width); candidate.change(height, width: width)
            if kind == .standard {
                let row = descendants(candidate.host, of: TrackMixerNativeControlView.self).first!
                let name = descendants(row, of: TrackDragTitleView.self).first!
                let rect = name.convert(name.bounds, to: row)
                let leading = MixerTrackIdentityLayout.nameLeading(rowHeight: height, canEnlarge: true)
                expect(abs(rect.minX - leading) <= 1 && abs(rect.maxY - height + 1) <= 1,
                       "Track name must follow the icon placement at height \(height), width \(width): \(rect), leading \(leading), row \(row.bounds)")
                let rail = descendants(row, of: DirectVolumeSliderView.self).first { !$0.mini }!
                expect(rail.isHiddenOrHasHiddenAncestor == MixerTrackIdentityLayout.iconIsInline(rowHeight: height, canEnlarge: true),
                       "The fader must remain visible until the icon moves next to the track name")
                if !rail.isHiddenOrHasHiddenAncestor {
                    expect(rail.bounds.width <= MixerTrackIdentityLayout.maximumTrackFaderWidth && rail.bounds.width > 0,
                           "Expanded track fader must fit the sidebar")
                }
                continue
            }
            let a = frames(baseline), b = frames(candidate)
            for key in ["title", "slider", "meter"] {
                expect(a[key]!.count == b[key]!.count, "View identities mismatch \(kind) h\(height) w\(width) \(key): \(a[key]!.count) vs \(b[key]!.count)")
                for (old,new) in zip(a[key]!,b[key]!) {
                    // Hidden zero-sized controls stay outside the clipped row.
                    if old.minX > width || old.width <= 0 || old.height <= 0 { continue }
                    expect(abs(old.minX-new.minX)<1.1 && abs(old.minY-new.minY)<1.1 && abs(old.width-new.width)<1.1 && abs(old.height-new.height)<1.1, "Geometry \(kind) h\(height) \(key): \(old) vs \(new)")
                }
            }
        }
        }
        baseline.window.close();candidate.window.close()
    }
    print("NATIVE_ROW_CANONICAL_GEOMETRY_OK 5 kinds x12 heights x3 widths")
} else {
    let variant = CommandLine.arguments.contains("--candidate")
    let fixture = FixtureWindow(candidate: variant, kinds: Array(repeating: .standard, count: 47))
    for height in [64.0,72,64] { fixture.change(height) }
    Counts.reset()
    let started = ProcessInfo.processInfo.systemUptime
    let widths = CommandLine.arguments.contains("--width")
    let heights = widths ? Array(stride(from: 248.0, through: 416, by: 6)) + Array(stride(from: 410.0, through: 248, by: -6))
        : Array(stride(from: 64.0, through: 112, by: 2)) + Array(stride(from: 110.0, through: 64, by: -2))
    if CommandLine.arguments.contains("--live-resize") { NativeSidebarResizeActivity.shared.begin(owner: fixture.host) }
    for value in heights { if widths { fixture.change(64, width: value) } else { fixture.change(value) } }
    NativeSidebarResizeActivity.shared.end(owner: fixture.host)
    fixture.settle()
    let elapsed = (ProcessInfo.processInfo.systemUptime-started)*1000
    let result: [String:Any] = ["candidate":variant,"steps":heights.count,"origin":Counts.origin,"size":Counts.size,"slotLayouts":Counts.slotLayouts,"rootUpdates":Counts.update,"nativeSliders":descendants(fixture.host,of:DirectVolumeSliderView.self).count,"elapsedMS":elapsed]
    print(String(data: try! JSONSerialization.data(withJSONObject: result,options:.sortedKeys),encoding:.utf8)!)
    fixture.window.close()
}

}
MainActor.assumeIsolated { run() }
