import AppKit

let app = NSApplication.shared
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80), styleMask: [.borderless], backing: .buffered, defer: false)
private let slider = DirectVolumeSliderView(frame: NSRect(x: 0, y: 0, width: 200, height: 27))
slider.minValue = -60; slider.maxValue = 12
slider.synchronizeModel(0)
window.contentView!.addSubview(slider)
var delivered = -60.0
var commits = 0
slider.changed = { delivered = $0 }
slider.editingChanged = { editing, _ in if !editing { commits += 1 } }
func event(_ type: NSEvent.EventType, _ x: Double, _ clicks: Int = 1) -> NSEvent {
    NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 13), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
}
slider.mouseDown(with: event(.leftMouseDown, 100))
precondition(abs(delivered + 24) < 1, "click jumps directly to position")
slider.mouseDragged(with: event(.leftMouseDragged, 150))
let dragged = delivered
slider.synchronizeModel(0)
precondition(slider.doubleValue == dragged, "redraw during drag must not overwrite pointer")
slider.mouseUp(with: event(.leftMouseUp, 150))
precondition(delivered == dragged && slider.doubleValue == dragged && commits == 1, "release preserves dragged volume")
slider.synchronizeModel(0)
precondition(slider.doubleValue == dragged, "stale committed value after release must not revert fader")
slider.synchronizeModel(dragged - 2)
precondition(slider.doubleValue == dragged, "an out-of-order intermediate preview cannot overwrite the released pointer before final model confirmation")
slider.synchronizeModel(dragged)
slider.synchronizeModel(-10)
precondition(slider.doubleValue == -10, "new external volume must still be accepted")
slider.mouseDown(with: event(.leftMouseDown, 30, 2))
slider.mouseUp(with: event(.leftMouseUp, 30, 2))
precondition(delivered == 0 && slider.doubleValue == 0 && commits == 2, "double click resets without a mouse-up jump")

// Virtualization can remove a dragged row while the mouse is still down.
// Retain the original callback and pointer value through a model/view update,
// then complete after layout, even if mouseUp is delivered late.
var originalPreviews: [Double] = []
var originalCompletions: [Double] = []
var replacementPreviews: [Double] = []
var replacementCompletions: [Double] = []
slider.changed = { originalPreviews.append($0) }
slider.editingChanged = { editing, value in if !editing { originalCompletions.append(value) } }
slider.mouseDown(with: event(.leftMouseDown, 90))
slider.changed = { replacementPreviews.append($0) }
slider.editingChanged = { editing, value in if !editing { replacementCompletions.append(value) } }
slider.mouseDragged(with: event(.leftMouseDragged, 145))
let detachedValue = slider.doubleValue
let previewCount = originalPreviews.count
slider.removeFromSuperview()
precondition(!slider.trackingPointer && originalCompletions.isEmpty, "detaching ends native tracking without publishing during layout")
slider.finishPointerEditing(deferred: true)
slider.mouseUp(with: event(.leftMouseUp, 145))
slider.synchronizeModel(-8)
RunLoop.main.run(until: Date().addingTimeInterval(0.02))
precondition(originalCompletions == [detachedValue], "detachment commits the exact captured pointer value once to its original target")
precondition(originalPreviews.count == previewCount && replacementPreviews.isEmpty && replacementCompletions.isEmpty, "completion must not replay preview callbacks or target a replacement control")

// A queued completion must survive the native view itself being released.
var releasedCompletions: [Double] = []
private weak var releasedSlider: DirectVolumeSliderView?
var releasedValue = 0.0
autoreleasepool {
    let temporary = DirectVolumeSliderView(frame: NSRect(x: 0, y: 0, width: 200, height: 27))
    temporary.mini = true; temporary.minValue = -1; temporary.maxValue = 1
    temporary.synchronizeModel(0)
    temporary.editingChanged = { editing, value in if !editing { releasedCompletions.append(value) } }
    window.contentView!.addSubview(temporary)
    temporary.mouseDown(with: event(.leftMouseDown, 160))
    releasedValue = temporary.doubleValue
    window.makeFirstResponder(window.contentView)
    temporary.removeFromSuperview()
    releasedSlider = temporary
}
precondition(releasedSlider == nil, "the pan view is released before its deferred completion")
RunLoop.main.run(until: Date().addingTimeInterval(0.02))
precondition(releasedCompletions == [releasedValue], "detached pan completion survives without retaining or dereferencing its view")
print("FADER_INTERACTION_OK")

// A retained row slot can switch tracks without dismantling its slider. The
// same numeric model value belongs to a new target and must replace old preview.
private let recycled = DirectVolumeSliderView(frame: NSRect(x: 0, y: 0, width: 200, height: 27))
let firstProject = UUID(), nextProject = UUID(), firstTrack = UUID(), nextTrack = UUID()
recycled.rebind(project: firstProject, track: firstTrack)
recycled.synchronizeModel(0)
window.contentView!.addSubview(recycled)
var recycledCommits: [(UUID, Double)] = []
recycled.editingChanged = { editing, value in if !editing { recycledCommits.append((firstTrack, value)) } }
recycled.mouseDown(with: event(.leftMouseDown, 140))
let firstTargetValue = recycled.doubleValue
precondition(window.firstResponder === recycled)
recycled.rebind(project: firstProject, track: firstTrack)
recycled.synchronizeModel(0)
precondition(recycled.trackingPointer && recycled.doubleValue == firstTargetValue, "same-target redraw retains the active pointer edit")
recycled.rebind(project: firstProject, track: nextTrack)
recycled.synchronizeModel(0)
precondition(!recycled.trackingPointer && recycled.doubleValue == 0, "a different track resets stale preview even when both committed values equal zero")
precondition(window.firstResponder !== recycled, "keyboard focus cannot silently follow a recycled slider to another track")
precondition(recycledCommits.isEmpty, "rebinding during layout defers the old target's completion")
recycled.editingChanged = { editing, value in if !editing { recycledCommits.append((nextTrack, value)) } }
recycled.mouseUp(with: event(.leftMouseUp, 140))
recycled.mouseDown(with: event(.leftMouseDown, 110))
let nextTargetValue = recycled.doubleValue
RunLoop.main.run(until: Date().addingTimeInterval(0.02))
precondition(recycledCommits.count == 1 && recycledCommits[0].0 == firstTrack && recycledCommits[0].1 == firstTargetValue, "the captured old target commits once after reuse")
precondition(recycled.trackingPointer && recycled.doubleValue == nextTargetValue, "deferred old completion cannot alter the next target's pointer edit")
recycled.mouseUp(with: event(.leftMouseUp, 110))
precondition(recycledCommits.count == 2 && recycledCommits[1].0 == nextTrack && recycledCommits[1].1 == nextTargetValue, "new target independently commits its own value")
recycled.rebind(project: nextProject, track: nextTrack)
recycled.synchronizeModel(0)
precondition(recycled.doubleValue == 0 && !recycled.trackingPointer, "a different project also resets the cached value even if track IDs and committed values match")
recycled.rebind(project: nextProject, track: nil)
recycled.synchronizeModel(-2)
precondition(recycled.doubleValue == -2, "Master's nil-track identity stays distinct from a track")
print("FADER_RECYCLING_TARGET_IDENTITY_DEFERRED_COMPLETION_FOCUS_AND_MODEL_RESET_OK")

private let linkedA = DirectVolumeSliderView(frame: NSRect(x: 0,y: 0,width: 200,height: 27))
private let linkedB = DirectVolumeSliderView(frame: NSRect(x: 0,y: 30,width: 200,height: 27))
let linkedProject = UUID(), leftID = UUID(), rightID = UUID()
linkedA.rebind(project: linkedProject,track: leftID); linkedB.rebind(project: linkedProject,track: rightID)
linkedA.linkedTrack = rightID; linkedB.linkedTrack = leftID
window.contentView!.addSubview(linkedA); window.contentView!.addSubview(linkedB)
linkedA.synchronizeModel(0); linkedB.synchronizeModel(0)
linkedA.mouseDown(with: event(.leftMouseDown, 80))
linkedA.mouseDragged(with: event(.leftMouseDragged, 160))
precondition(linkedA.trackingPointer && linkedB.doubleValue == linkedA.doubleValue, "linked fader moves before mouseUp without waiting for SwiftUI")
linkedB.synchronizeModel(-12)
precondition(linkedB.doubleValue == linkedA.doubleValue, "delayed model redraw cannot overwrite the live partner")
linkedA.mouseUp(with: event(.leftMouseUp, 160))
linkedA.mini = true; linkedB.mini = true
linkedA.rotary = true; linkedB.rotary = true
linkedA.minValue = -1; linkedA.maxValue = 1; linkedB.minValue = -1; linkedB.maxValue = 1
linkedA.doubleValue = 0; linkedB.doubleValue = 0
linkedA.mouseDown(with: event(.leftMouseDown, 40))
linkedA.mouseDragged(with: event(.leftMouseDragged, 170))
precondition(linkedA.trackingPointer && linkedB.doubleValue == -linkedA.doubleValue, "linked pan mirrors each drag event before release")
linkedA.mouseUp(with: event(.leftMouseUp, 170))
linkedB.resetToUnity()
precondition(linkedA.doubleValue == 0 && linkedB.doubleValue == 0, "reset from either linked side centers both")
linkedB.linkedTrack = nil
let unlinkedValue = linkedB.doubleValue
linkedA.mouseDown(with: event(.leftMouseDown, 40))
linkedA.mouseDragged(with: event(.leftMouseDragged, 170))
precondition(linkedB.doubleValue == unlinkedValue, "unlinked controls cannot receive stale mirroring")
linkedA.mouseUp(with: event(.leftMouseUp, 40))
print("LINKED_FADER_AND_PAN_IMMEDIATE_DRAG_MIRROR_BEFORE_RELEASE_OK")

private let vertical = DirectVolumeSliderView(frame: NSRect(x: 210, y: 0, width: 28, height: 80))
vertical.vertical = true; vertical.rebind(project: firstProject, track: firstTrack)
private let duplicate = DirectVolumeSliderView(frame: NSRect(x: 0, y: 40, width: 200, height: 27))
duplicate.rebind(project: firstProject, track: firstTrack)
window.contentView!.addSubview(vertical); window.contentView!.addSubview(duplicate)
func localEvent(_ view: NSView, _ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
    NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
}
vertical.mouseDown(with: localEvent(vertical, .leftMouseDown, NSPoint(x: 14, y: 8)))
precondition(vertical.doubleValue == 12 && duplicate.doubleValue == 12, "vertical top is +12 and existing mixer mirrors before release")
vertical.mouseDragged(with: localEvent(vertical, .leftMouseDragged, NSPoint(x: 14, y: 72)))
precondition(vertical.doubleValue == -60 && duplicate.doubleValue == -60, "vertical bottom is silence and both mixers follow")
vertical.mouseUp(with: localEvent(vertical, .leftMouseUp, NSPoint(x: 14, y: 72)))
vertical.resetToUnity(); precondition(duplicate.doubleValue == 0)
vertical.mini = true; vertical.rotary = true; vertical.vertical = false; vertical.minValue = -1; vertical.maxValue = 1
vertical.mouseDown(with: localEvent(vertical, .leftMouseDown, NSPoint(x: 14, y: 40)))
precondition(vertical.doubleValue == 0, "knob mouseDown must not jump")
vertical.mouseDragged(with: localEvent(vertical, .leftMouseDragged, NSPoint(x: 14, y: 0)))
precondition(vertical.doubleValue == 0.5, "dragging knob up pans right with stable relative movement")
vertical.mouseUp(with: localEvent(vertical, .leftMouseUp, NSPoint(x: 14, y: 0)))
print("FOOTER_MIXER_VERTICAL_FADER_ROTARY_PAN_AND_SHARED_TRACK_LIVE_SYNC_OK")

// Selected, unlinked tracks receive their own computed value on each native event.
linkedA.linkedTrack = nil; linkedB.linkedTrack = nil
linkedA.rotary = false; linkedB.rotary = false
linkedA.mini = false; linkedB.mini = false
linkedA.minValue = -60; linkedA.maxValue = 12; linkedB.minValue = -60; linkedB.maxValue = 12
var groupValues: [UUID:Double] = [:]
linkedA.groupValues = { groupValues }
linkedA.changed = { value in
    let gain = value <= -60 ? 0 : pow(10, value / 20)
    groupValues = [leftID: gain, rightID: gain * 0.5]
}
linkedA.mouseDown(with: event(.leftMouseDown, 100))
linkedA.mouseDragged(with: event(.leftMouseDragged, 150))
precondition(abs(linkedB.doubleValue - (linkedA.doubleValue + 20 * log10(0.5))) < 0.000001, "Selected unlinked faders preserve their dB difference before release")
linkedA.mouseUp(with: event(.leftMouseUp, 150))
linkedA.mini = true; linkedB.mini = true
linkedA.minValue = -1; linkedA.maxValue = 1; linkedB.minValue = -1; linkedB.maxValue = 1
linkedA.changed = { groupValues = [leftID: $0, rightID: min(1, $0 + 0.2)] }
linkedA.mouseDown(with: event(.leftMouseDown, 100))
linkedA.mouseDragged(with: event(.leftMouseDragged, 130))
precondition(abs(linkedB.doubleValue - (linkedA.doubleValue + 0.2)) < 0.000001, "Selected pan follows live without becoming the inverse unless linked")
linkedA.mouseUp(with: event(.leftMouseUp, 130))
print("SELECTED_TRACK_FADER_AND_PAN_LIVE_MIRROR_BEFORE_RELEASE_OK")

MainActor.assumeIsolated {
    let themedSkin = MixerConsoleFaderLayers()
    for vertical in [false, true] {
        let frame = vertical ? CGRect(x: 0, y: 0, width: 22, height: 160) : CGRect(x: 0, y: 0, width: 180, height: 18)
        for theme: JarasInterfaceTheme in [.dark, .lightDark, .dark] {
            themedSkin.update(frame: frame, vertical: vertical, fraction: 0.5, theme: theme)
            let thumb = themedSkin.root.sublayers!.dropLast().last! as! CAGradientLayer
            let colors = thumb.colors as! [CGColor]
            let expected: UInt32 = theme == .lightDark ? 0x909092 : 0x272728
            precondition(colors[1] == MixerMeterStyle.cgColor(expected), "Changing the theme must update an existing fader")
            precondition(thumb.opacity == (vertical ? 1 : 0.62))
        }
    }
    let verticalMeterSlider = DirectVolumeSliderView(frame: NSRect(x: 0, y: 0, width: 32, height: 150))
    verticalMeterSlider.vertical = true
    verticalMeterSlider.synchronizeModel(0)
    window.contentView!.addSubview(verticalMeterSlider)
    let sliderMeter = TrackMeterLevel()
    verticalMeterSlider.bindMeter(sliderMeter)
    let faderBacking = verticalMeterSlider.layer!.sublayers!.first!
    let railBacking = faderBacking.sublayers!.first!
    let thumbBacking = faderBacking.sublayers!.first(where: { $0 is CAShapeLayer })!
    let thumbBeforeRelease = thumbBacking.frame
    let firstMeterChannel = (railBacking.sublayers!.first as! CAGradientLayer).mask!.sublayers!.first!
    verticalMeterSlider.needsDisplay = false
    sliderMeter.update(left: 0.5, right: 0.25, elapsed: 1.0 / 30)
    let meterHeight = firstMeterChannel.frame.height
    precondition(meterHeight > 0 && meterHeight < railBacking.frame.height)
    precondition(firstMeterChannel.frame.maxY == railBacking.bounds.maxY)
    sliderMeter.update(peak: 0, elapsed: 1.0 / 30)
    precondition(firstMeterChannel.frame.height < meterHeight)
    precondition(thumbBacking.frame == thumbBeforeRelease && !verticalMeterSlider.needsDisplay)
    print("VERTICAL_FADER_RELEASE_UPDATES_LAYERS_WITHOUT_REPAINT_OK")

    verticalMeterSlider.setFrameSize(NSSize(width: 66, height: 150))
    verticalMeterSlider.matteThumb = true
    verticalMeterSlider.updateFaderLayers()
    let skin = verticalMeterSlider.layer!.sublayers!.last!
    let grip = skin.sublayers!.dropLast().last!.frame
    let mark = skin.sublayers!.last!.frame
    precondition(!skin.isHidden && skin.frame.midX == FooterMixerMetrics.faderCenter)
    precondition(grip.height > grip.width && mark.width > mark.height)
    precondition(railBacking.frame.midX == FooterMixerMetrics.meterCenter)
    precondition(railBacking.frame.width == MixerMeterStyle.railThickness)
    precondition(skin.frame.maxX < railBacking.frame.minX)
    precondition(abs(skin.frame.minY + grip.midY - railBacking.frame.minY - railBacking.frame.height / 6) < 0.51)
    let trackGripLength = MixerConsoleFaderGeometry.gripLength(200, vertical: false)
    for width in [FooterMixerMetrics.focusSliderWidth, FooterMixerMetrics.faderControlWidth] {
        verticalMeterSlider.setFrameSize(NSSize(width: width, height: 150))
        for db in [-60.0, 0, 12] {
            verticalMeterSlider.doubleValue = db
            verticalMeterSlider.updateFaderLayers()
            let groove = skin.sublayers!.first!
            let thumb = skin.sublayers!.dropLast().last!
            precondition(groove.frame.width == 4 && groove.cornerRadius == 0)
            precondition(groove.frame.minY + skin.frame.minY == railBacking.frame.minY)
            precondition(groove.frame.maxY + skin.frame.minY == railBacking.frame.maxY)
            precondition(thumb.frame.height == trackGripLength && thumb.frame.width == 20)
            precondition(thumb.opacity == 1 && skin.bounds.contains(thumb.frame),
                         "Hoz Mixer and Track I use a fully opaque grip at every gain")
            let grab = NSPoint(x: skin.frame.minX + thumb.frame.midX,
                               y: skin.frame.minY + (db == 12 ? thumb.frame.maxY - 1 : thumb.frame.minY + 1))
            verticalMeterSlider.mouseDown(with: localEvent(verticalMeterSlider, .leftMouseDown, grab))
            precondition(abs(verticalMeterSlider.doubleValue - db) < 0.01, "Grabbing the visible end must preserve the gain")
            verticalMeterSlider.mouseUp(with: localEvent(verticalMeterSlider, .leftMouseUp, grab))
            precondition(skin.frame.maxX < railBacking.frame.minX)
        }
    }
    print("HOZ_AND_FOCUS_SQUARE_GROOVE_ALIGNED_WITH_METER_AT_BOTH_ENDS_OK")
}

MainActor.assumeIsolated {
    let row = DirectVolumeSliderView(frame: NSRect(x: 0, y: 0, width: 170, height: 22))
    window.contentView!.addSubview(row)
    row.rebind(project: UUID(), track: UUID())
    for width: CGFloat in [76, 124, 170] {
        row.setFrameSize(CGSize(width: width, height: 22))
        for db in [-60.0, -24, 0, 12] {
            row.doubleValue = db
            row.updateFaderLayers()
            let skin = row.layer!.sublayers!.last!
            let grip = skin.sublayers!.dropLast().last!.frame
            let mark = skin.sublayers!.last!
            precondition(skin.bounds.contains(grip) && grip.width > grip.height)
            precondition(mark.frame.height > mark.frame.width && abs(mark.frame.midX - grip.midX) < 0.01)
            let rgb = mark.backgroundColor!.components!
            precondition(rgb[0] > 0.95 && rgb[1] > 0.55 && rgb[2] < 0.45)
            row.mouseDown(with: event(.leftMouseDown, grip.midX + grip.width * 0.35))
            precondition(abs(row.doubleValue - db) < 0.001, "Grabbing the side of the wide grip must preserve gain")
            row.mouseUp(with: event(.leftMouseUp, grip.midX + grip.width * 0.35))
        }
    }
    for track: UUID? in [nil, UUID()] {
        row.rebind(project: UUID(), track: track)
        let stereo = TrackMeterLevel()
        row.bindMeter(stereo)
        stereo.update(left: 1, right: 0.25, elapsed: 1.0 / 30)
        let layers = row.layer!.sublayers!.last!.sublayers!
        let well = layers[0], signal = layers[1]
        precondition(signal.frame == well.frame)
        let channels = signal.sublayers!.first!.mask!.sublayers!
        precondition(channels[0].frame.minY == 0 && channels[1].frame.maxY == well.bounds.height)
        precondition(channels[0].frame.minX == 0 && channels[1].frame.minX == 0)
        precondition(channels[0].frame.width > channels[1].frame.width && channels[1].frame.width > 0)
        precondition(layers[2].isHidden && layers[3].isHidden, "Static guides must not cover the horizontal meter")
        precondition(layers[layers.count-2].opacity > 0 && layers[layers.count-2].opacity < 1)
    }
    print("TRACK_AND_TRANSPORT_FULL_RAIL_STEREO_METER_AND_TRANSLUCENT_GRIP_OK")
}
