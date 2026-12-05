import AppKit
import ObjectiveC

private enum CursorSetProbe {
    static var enabled = false
    static var calls = 0
}
private extension NSCursor {
    @objc func catliveRecordedSet() {
        if CursorSetProbe.enabled { CursorSetProbe.calls += 1 }
        catliveRecordedSet()
    }
}
// Instrument the real public set method, including calls from the production
// implementation. The fixture restores the original method before finishing.
let cursorSetMethod = class_getInstanceMethod(NSCursor.self, NSSelectorFromString("set"))!
let cursorProbeMethod = class_getInstanceMethod(NSCursor.self, NSSelectorFromString("catliveRecordedSet"))!
method_exchangeImplementations(cursorSetMethod, cursorProbeMethod)

final class GridCursorWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    var gridCursorInvalidations = 0
    var pointerLocation: CGPoint?
    override var mouseLocationOutsideOfEventStream: NSPoint {
        pointerLocation ?? super.mouseLocationOutsideOfEventStream
    }
    override func invalidateCursorRects(for view: NSView) {
        if view is GridSelectionView { gridCursorInvalidations += 1 }
        super.invalidateCursorRects(for: view)
    }
}
let application = NSApplication.shared
let window = GridCursorWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
let grid = GridSelectionView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
window.contentView = grid
grid.headerHeight = 71
grid.updateTrackingAreas()
let initialTracking = grid.trackingAreas.first!
for offset in 0..<120 {
    grid.setBoundsOrigin(CGPoint(x: CGFloat(offset) * 0.25, y: 0))
    grid.updateTrackingAreas()
    precondition(grid.trackingAreas.count == 1 && grid.trackingAreas.first === initialTracking,
                 "scrolling retains automatic visible-rect mouse tracking")
}
grid.setBoundsOrigin(.zero)
grid.updateTrackingAreas()
let cursorLayout = GridSelectionLayout(items: [
    GridSelectionItem(id: UUID(), rect: CGRect(x: 10, y: 100, width: 40, height: 80), duration: 40)
], timeCoordinates: true)
grid.updateLayout(cursorLayout, pixelsPerSecond: 1)
let cursorInvalidationsBeforeZoom = window.gridCursorInvalidations
for scale: CGFloat in [1.2, 1.5, 0.75, 0.25, 16, 1] {
    grid.updateLayout(cursorLayout, pixelsPerSecond: scale)
    grid.updateTrackingAreas()
}
window.pointerLocation = grid.convert(CGPoint(x: 101, y: 140), to: nil)
grid.updateLayout(cursorLayout, pixelsPerSecond: 10)
precondition(NSCursor.current == NSCursor.resizeLeftRight,
             "zoom immediately refreshes the stationary pointer's item edge cursor")
grid.updateLayout(cursorLayout, pixelsPerSecond: 1)
precondition(NSCursor.current == NSCursor.arrow,
             "zoom removes a stale item edge cursor without rebuilding cursor rectangles")
window.pointerLocation = nil
precondition(window.gridCursorInvalidations == cursorInvalidationsBeforeZoom,
             "scale-only updates retain the fixed body cursor rectangle")
let cursorInvalidationsBeforeResize = window.gridCursorInvalidations
grid.setFrameSize(CGSize(width: 760, height: 560))
grid.updateTrackingAreas()
precondition(window.gridCursorInvalidations > cursorInvalidationsBeforeResize,
             "native frame resizing still invalidates cursor coverage")
grid.setFrameSize(CGSize(width: 800, height: 600))
grid.updateTrackingAreas()
let cursorInvalidationsBeforeBounds = window.gridCursorInvalidations
grid.setBoundsOrigin(CGPoint(x: 4, y: 7))
grid.updateTrackingAreas()
precondition(window.gridCursorInvalidations > cursorInvalidationsBeforeBounds,
             "changed view bounds update body cursor coverage")
grid.setBoundsOrigin(.zero)
grid.updateTrackingAreas()
let cursorInvalidationsBeforeHeader = window.gridCursorInvalidations
grid.headerHeight = 87
precondition(window.gridCursorInvalidations > cursorInvalidationsBeforeHeader,
             "changing the ruler height updates body cursor coverage")
grid.headerHeight = 71
print("GRID_ZOOM_REUSES_CURSOR_RECTANGLES_RESIZE_AND_HEADER_INVALIDATE_OK")
let first = UUID(), second = UUID(), third = UUID()
grid.items = [GridSelectionItem(id: first, rect: CGRect(x: 100,y: 100,width: 60,height: 30)),
              GridSelectionItem(id: second, rect: CGRect(x: 230,y: 150,width: 60,height: 30)),
              GridSelectionItem(id: third, rect: CGRect(x: 400,y: 300,width: 80,height: 30))]
var selections: [Set<UUID>] = []
grid.selectionChanged = { selections.append($0) }
var marqueeStarts = 0, followPausedByMarquee = false
// The controller keeps this pause after release, just like a ruler click.
grid.marqueeBegan = { marqueeStarts += 1; followPausedByMarquee = true }
func event(_ type: NSEvent.EventType, _ point: CGPoint, modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1) -> NSEvent {
    NSEvent.mouseEvent(with: type, location: grid.convert(point, to: nil), modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: clicks, pressure: 1)!
}
// The real Program Change head must receive the event before the grid's
// window monitor starts marquee selection or places the edit cursor.
do {
    let head = ProgramChangeHeadInputView(frame: CGRect(x: 310, y: 210, width: 62, height: 20))
    var selectedHead = 0, copied = 0, pasted = 0, removed = 0
    head.select = { selectedHead += 1 }; head.copyMarker = { copied += 1 }; head.remove = { removed += 1 }
    grid.addSubview(head)
    let point = CGPoint(x: 330, y: 220)
    for type: NSEvent.EventType in [.leftMouseDown, .rightMouseDown] {
        precondition(!grid.handlePointerEvent(event(type, point)), "Grid monitor must yield Program Change heads")
        precondition(grid.hitTest(grid.convert(point, to: grid.superview)) === head,
                     "Fast native body hit testing must deliver the marker menu")
    }
    precondition(!grid.handlePointerEvent(event(.leftMouseDown, point, modifiers: .control)))
    head.mouseDown(with: event(.leftMouseDown, point))
    precondition(selectedHead == 1 && window.firstResponder === head)
    let menu = head.markerContextMenu()
    precondition(menu.items.map(\.tag) == [1, 2, 3] && !menu.items[1].isEnabled)
    menu.performActionForItem(at: 0); menu.performActionForItem(at: 2)
    precondition(copied == 1 && removed == 1)
    head.pasteMarker = { pasted += 1 }
    let withClipboard = head.markerContextMenu()
    precondition(withClipboard.items[1].isEnabled)
    withClipboard.performActionForItem(at: 1)
    precondition(pasted == 1)
    head.isHidden = true
    precondition(grid.hitTest(grid.convert(point, to: grid.superview)) === grid)
    head.isHidden = false
    NativeTimelineInputGate.shared.setBlocked(true, for: window)
    precondition(grid.hitTest(grid.convert(point, to: grid.superview)) == nil)
    NativeTimelineInputGate.shared.setBlocked(false, for: window)
    head.removeFromSuperview()
    print("PROGRAM_CHANGE_HEAD_INPUT_MENU_COPY_PASTE_DELETE_AND_HIDDEN_MODAL_GATES_OK")
}
func drag(_ from: CGPoint, _ to: CGPoint, modifiers: NSEvent.ModifierFlags = []) {
    let starts = marqueeStarts; followPausedByMarquee = false
    precondition(grid.handlePointerEvent(event(.rightMouseDown, from, modifiers: modifiers)))
    precondition(marqueeStarts == starts, "A context-menu click must not pause playback following")
    precondition(grid.handlePointerEvent(event(.rightMouseDragged, to, modifiers: modifiers)))
    precondition(marqueeStarts == starts + 1 && followPausedByMarquee, "Starting a marquee must pause playback following once")
    // A delayed hosting update must not overwrite an in-progress selection.
    grid.updateSelection([])
    precondition(grid.handlePointerEvent(event(.rightMouseUp, to, modifiers: modifiers)))
    precondition(marqueeStarts == starts + 1 && followPausedByMarquee, "Mouse release must not resume playback following")
}
for pair in [(CGPoint(x: 90,y: 90),CGPoint(x: 300,y: 190)),
             (CGPoint(x: 300,y: 190),CGPoint(x: 90,y: 90)),
             (CGPoint(x: 90,y: 190),CGPoint(x: 300,y: 90)),
             (CGPoint(x: 300,y: 90),CGPoint(x: 90,y: 190))] {
    drag(pair.0,pair.1)
    precondition(grid.selected == [first,second], "marquee works in all four diagonal directions")
}
for pair in [(CGPoint(x: 90,y: 115),CGPoint(x: 180,y: 115)),
             (CGPoint(x: 180,y: 115),CGPoint(x: 90,y: 115)),
             (CGPoint(x: 120,y: 90),CGPoint(x: 120,y: 140)),
             (CGPoint(x: 120,y: 140),CGPoint(x: 120,y: 90))] {
    drag(pair.0,pair.1)
    precondition(grid.selected == [first], "flat horizontal/vertical selection works in both directions")
}
grid.updateSelection([third])
drag(CGPoint(x: 300,y: 190),CGPoint(x: 90,y: 90),modifiers: .control)
precondition(grid.selected == [first,second,third], "Control adds to the selection")
var seeks: [CGFloat] = []
var freeSeeks: [Bool] = []
grid.seek = { x,free in seeks.append(x); freeSeeks.append(free) }
for x in [320.0,500.0,310.0,700.0] {
    let before = seeks.count
    precondition(grid.handlePointerEvent(event(.leftMouseDown, CGPoint(x: x,y: 220))))
    precondition(seeks.count == before, "blank grid presses cannot move the cursor before release")
    precondition(grid.handlePointerEvent(event(.leftMouseUp, CGPoint(x: x,y: 220))))
}
precondition(seeks == [320,500,310,700], "every blank grid click reaches seek exactly once")
precondition(freeSeeks.allSatisfy { !$0 })
precondition(grid.handlePointerEvent(event(.leftMouseDown, CGPoint(x: 321.75,y: 220), modifiers: .shift)))
precondition(grid.handlePointerEvent(event(.leftMouseUp, CGPoint(x: 321.75,y: 220), modifiers: .shift)))
precondition(seeks.last == 321.75 && freeSeeks.last == true, "Shift cursor clicks preserve the exact coordinate and bypass snapping using the event's own modifiers")
precondition(!grid.handlePointerEvent(event(.leftMouseDown,CGPoint(x: 500,y: 40))), "headers retain their own cursor/region gestures")
var moved: [UUID] = []
for modifiers: NSEvent.ModifierFlags in [[], .shift] {
    let before = seeks.count
    precondition(grid.handlePointerEvent(event(.leftMouseDown, CGPoint(x: 130,y: 122), modifiers: modifiers)))
    precondition(seeks.count == before, "item presses must leave the cursor unchanged until release")
    precondition(grid.handlePointerEvent(event(.leftMouseUp, CGPoint(x: 130,y: 122), modifiers: modifiers)))
    if modifiers.contains(.shift) {
        precondition(seeks.count == before + 1 && seeks.last == 130 && freeSeeks.last == true,
                     "Shift item clicks seek exactly once without snapping and keep the selected range")
    } else {
        precondition(seeks.count == before + 1 && seeks.last == 130, "plain item body clicks seek exactly once at the clicked position")
        precondition(freeSeeks.last == false)
    }
    precondition(grid.selected == [first], "seeking from an item keeps item selection")
}
let seeksBeforeCancelledGestures = seeks.count
for point in [CGPoint(x: 320, y: 220), CGPoint(x: 130, y: 122), CGPoint(x: 101, y: 122)] {
    _ = grid.handlePointerEvent(event(.leftMouseDown, point))
    _ = grid.handlePointerEvent(event(.leftMouseDragged, CGPoint(x: point.x + 12, y: point.y)))
    _ = grid.handlePointerEvent(event(.leftMouseDragged, point))
    _ = grid.handlePointerEvent(event(.leftMouseUp, point))
    _ = grid.handlePointerEvent(event(.leftMouseDown, point))
    NativeTimelineInputGate.shared.cancelPendingClicks(for: window)
    _ = grid.handlePointerEvent(event(.leftMouseUp, point))
    _ = grid.handlePointerEvent(event(.leftMouseDown, point))
    NativeTimelineInputGate.shared.setBlocked(true, for: window)
    NativeTimelineInputGate.shared.setBlocked(false, for: window)
    _ = grid.handlePointerEvent(event(.leftMouseUp, point))
}
precondition(seeks.count == seeksBeforeCancelledGestures,
             "empty/item/edge drags, return-to-origin, wheel panning, and modal cancellation never seek")
_ = grid.handlePointerEvent(event(.leftMouseDown, CGPoint(x: 320, y: 220)))
_ = grid.handlePointerEvent(event(.leftMouseUp, CGPoint(x: 805, y: 220)))
precondition(seeks.count == seeksBeforeCancelledGestures, "release outside the grid cancels the click")
print("GRID_SEEK_ONLY_ON_RELEASE_DRAG_SCROLL_MODAL_AND_OUTSIDE_CANCEL_OK")
grid.move = { id,_,_,_ in moved.append(id) }
precondition(grid.handlePointerEvent(event(.leftMouseDown,CGPoint(x: 130,y: 122))))
precondition(grid.handlePointerEvent(event(.leftMouseDragged,CGPoint(x: 250,y: 172))))
NativeTimelineInputGate.shared.cancelPendingClicks(for: window)
precondition(grid.handlePointerEvent(event(.leftMouseUp,CGPoint(x: 250,y: 172))))
precondition(moved == [first,first], "wheel panning preserves an existing drag and its original item commit")
precondition(grid.handlePointerEvent(event(.leftMouseDown,CGPoint(x: 130,y: 122))))
NativeTimelineInputGate.shared.cancelPendingClicks(for: window)
precondition(grid.handlePointerEvent(event(.leftMouseDragged,CGPoint(x: 250,y: 172))))
precondition(grid.handlePointerEvent(event(.leftMouseUp,CGPoint(x: 250,y: 172))))
precondition(moved == [first,first], "panning before a drag starts cancels the latent item move")
var releasePosition: CGFloat = 0
grid.move = { _,_,y,ended in if ended { releasePosition = y } }
precondition(grid.handlePointerEvent(event(.leftMouseDown,CGPoint(x: 130,y: 122))))
precondition(grid.handlePointerEvent(event(.leftMouseDragged,CGPoint(x: 130,y: 650))))
precondition(grid.handlePointerEvent(event(.leftMouseUp,CGPoint(x: 130,y: 650))))
precondition(releasePosition.isNaN, "releasing outside the grid cancels a provisional track")

// Reproduce a scroll occurring before SwiftUI has delivered its next offset.
final class FlippedDocument: NSView { override var isFlipped: Bool { true } }
let outer = GridNativeScrollView(frame: NSRect(x: 0,y: 0,width: 800,height: 600))
let column = FlippedDocument(frame: NSRect(x: 0,y: 0,width: 800,height: 1200))
let inner = GridNativeScrollView(frame: NSRect(x: 100,y: 0,width: 700,height: 1200))
let document = FlippedDocument(frame: NSRect(x: 0,y: 0,width: 2400,height: 1200))
window.contentView = outer
outer.documentView = column; column.addSubview(inner); inner.documentView = document
grid.removeFromSuperview(); document.addSubview(grid)
grid.frame = NSRect(x: 0,y: 0,width: 700,height: 600)
grid.timelineOrigin = .zero
inner.contentView.scroll(to: CGPoint(x: 200,y: 0))
outer.contentView.scroll(to: CGPoint(x: 0,y: 100))
let viewport = grid.convert(inner.contentView.bounds, from: inner.contentView).intersection(grid.convert(outer.contentView.bounds, from: outer.contentView))
let click = CGPoint(x: viewport.minX+320,y: viewport.minY+220)
precondition(grid.handlePointerEvent(event(.leftMouseDown,click)))
precondition(grid.handlePointerEvent(event(.leftMouseUp,click)))
precondition(seeks.last == 520, "seek uses native scroll bounds, even while the hosted offset is stale")
grid.items = [GridSelectionItem(id: first, rect: CGRect(x: 300,y: 220,width: 60,height: 30))]
drag(CGPoint(x: viewport.minX+180,y: viewport.minY+165),CGPoint(x: viewport.minX+90,y: viewport.minY+110))
precondition(grid.selected == [first], "reverse selection uses the same scrolled coordinates as drawing")
print("GRID_SELECTION_ALL_DIRECTIONS_CLICK_DRAG_AND_NATIVE_SCROLL_OK")

// Native pinning must not require a SwiftUI render or updated timelineOrigin.
let pinnedSelection = NativeTimelinePinnedView(frame: document.bounds)
pinnedSelection.pinHorizontally = true
pinnedSelection.host = grid
grid.removeFromSuperview(); pinnedSelection.addSubview(grid); document.addSubview(pinnedSelection)
let pinnedHeader = NativeTimelinePinnedView(frame: document.bounds)
let headerHost = FlippedDocument(frame: NSRect(x: 0,y: 0,width: document.frame.width,height: grid.headerHeight))
pinnedHeader.host = headerHost
pinnedHeader.addSubview(headerHost); document.addSubview(pinnedHeader)
pinnedSelection.observeScroll(); pinnedHeader.observeScroll()
grid.timelineOrigin = CGPoint(x: -23,y: -44) // Deliberately stale hosted state.
precondition(grid.frame.origin == CGPoint(x: 200,y: 100) && headerHost.frame.origin == CGPoint(x: 0,y: 100))
let fixedHeaderWindowY = headerHost.convert(CGPoint.zero, to: nil).y
let fixedSelectionWindowOrigin = grid.convert(CGPoint.zero, to: nil)
grid.updateTrackingAreas()
let cursorInvalidationsBeforePinnedScroll = window.gridCursorInvalidations
for origin in [CGPoint(x: 420,y: 160),CGPoint(x: 800,y: 400),CGPoint(x: 780,y: 300)] {
    inner.contentView.scroll(to: CGPoint(x: origin.x,y: 0))
    outer.contentView.scroll(to: CGPoint(x: 0,y: origin.y))
    // Bounds notifications pin synchronously, before a run-loop or hosting pass.
    precondition(grid.frame.origin == origin,"selection host follows both live native clips without per-pixel SwiftUI publication")
    precondition(headerHost.frame.origin == CGPoint(x: 0,y: origin.y),"ruler host pins vertically while retaining its horizontal timeline coordinates")
    precondition(abs(headerHost.convert(CGPoint.zero,to: nil).y - fixedHeaderWindowY) < 0.001,"vertical scrolling never moves the ruler on screen")
    precondition(grid.convert(CGPoint.zero,to: nil) == fixedSelectionWindowOrigin,"the viewport-sized input host stays at one window position")
    grid.updateTrackingAreas()
}
precondition(window.gridCursorInvalidations == cursorInvalidationsBeforePinnedScroll,
             "pinned scrolling retains the same body cursor coverage without invalidation")
let liveOrigin = CGPoint(x: 780,y: 300)
grid.items = [GridSelectionItem(id: first,rect: CGRect(x: liveOrigin.x+160,y: liveOrigin.y+230,width: 120,height: 50))]
let blank = CGPoint(x: 340,y: 210)
precondition(grid.handlePointerEvent(event(.leftMouseDown,blank)))
precondition(grid.handlePointerEvent(event(.leftMouseUp,blank)))
precondition(seeks.last == liveOrigin.x+blank.x,"blank clicks use live native scroll bounds despite a deliberately stale SwiftUI origin")
let body = CGPoint(x: 200,y: 250)
precondition(grid.handlePointerEvent(event(.leftMouseDown,body)))
precondition(grid.handlePointerEvent(event(.leftMouseUp,body)) && grid.selected == [first],"item hit-testing follows both native clip offsets immediately")
precondition(!grid.handlePointerEvent(event(.leftMouseDown,CGPoint(x: 200,y: 40))),"the pinned ruler keeps exclusive control of its full header band after scrolling")
grid.updateSelection([])
drag(CGPoint(x: 100,y: 200),CGPoint(x: 300,y: 290))
precondition(grid.selected == [first],"marquee selection uses the same live native coordinates as the pinned drawing surface")
precondition(grid.timelineOrigin == CGPoint(x: -23,y: -44),"all native scroll interactions succeeded without a hosted offset update")
print("GRID_NATIVE_PINNED_HEADER_BOTH_AXES_INPUT_AND_STALE_HOSTED_ORIGIN_OK")
// Holding at an edge continues both axes without additional pointer events.
inner.contentView.scroll(to: .zero); outer.contentView.scroll(to: .zero)
grid.items = [GridSelectionItem(id: first, rect: CGRect(x: 150,y: 180,width: 40,height: 30)),
              GridSelectionItem(id: second, rect: CGRect(x: 850,y: 650,width: 40,height: 30)),
              GridSelectionItem(id: third, rect: CGRect(x: 20,y: 100,width: 20,height: 20))]
grid.updateSelection([third])
precondition(grid.handlePointerEvent(event(.rightMouseDown, CGPoint(x: 100,y: 150), modifiers: .shift)))
precondition(grid.handlePointerEvent(event(.rightMouseDragged, CGPoint(x: 699,y: 599), modifiers: .shift)))
for _ in 0..<24 { grid.advanceSelectionScroll(elapsed: 1.0/60) }
precondition(inner.contentView.bounds.minX > 200 && outer.contentView.bounds.minY > 200,
             "the held diagonal marquee scrolls both axes")
precondition(grid.selected == [first,second,third], "revealed clips join selection without dropping its original anchor or additive baseline")
precondition(grid.handlePointerEvent(event(.rightMouseDragged, CGPoint(x: 350,y: 300))))
let centeredOrigin = grid.frame.origin
for _ in 0..<10 { grid.advanceSelectionScroll(elapsed: 1.0/60) }
precondition(grid.frame.origin == centeredOrigin, "moving away from edges stops scrolling")
precondition(grid.handlePointerEvent(event(.rightMouseUp, CGPoint(x: 350,y: 300))))
for _ in 0..<10 { grid.advanceSelectionScroll(elapsed: 1.0/60) }
precondition(grid.frame.origin == centeredOrigin, "release cancels auto-scroll")
inner.contentView.scroll(to: CGPoint(x: 500,y: 0)); outer.contentView.scroll(to: CGPoint(x: 0,y: 500))
precondition(grid.handlePointerEvent(event(.rightMouseDown, CGPoint(x: 500,y: 400))))
precondition(grid.handlePointerEvent(event(.rightMouseDragged, CGPoint(x: 1,y: 72))))
for _ in 0..<20 { grid.advanceSelectionScroll(elapsed: 1.0/60) }
precondition(inner.contentView.bounds.minX < 320 && outer.contentView.bounds.minY < 320,
             "left and top edges scroll in the reverse direction")
NativeTimelineInputGate.shared.setBlocked(true, for: window)
let gatedOrigin = grid.frame.origin
grid.advanceSelectionScroll(elapsed: 1)
precondition(grid.frame.origin == gatedOrigin, "modal input cancels pending marquee scrolling")
NativeTimelineInputGate.shared.setBlocked(false, for: window)
inner.contentView.scroll(to: CGPoint(x: 780,y: 0)); outer.contentView.scroll(to: CGPoint(x: 0,y: 300))
print("GRID_MARQUEE_EDGE_SCROLL_BOTH_AXES_STABLE_ANCHOR_ADDITIVE_RELEASE_AND_GATE_OK")


// Item drags share the marquee edge timer but retain their original document
// anchor, including when the hosted offset and preview layout lag behind.
let moveBeforeEdgeTests = grid.move
var itemMoveStarts = 0
grid.itemMoveBegan = { itemMoveStarts += 1 }
var edgeMoves: [(UUID, CGSize, CGFloat, Bool)] = []
grid.move = { edgeMoves.append(($0, $1, $2, $3)) }
inner.contentView.scroll(to: CGPoint(x: 500, y: 0))
outer.contentView.scroll(to: CGPoint(x: 0, y: 300))
let heldPoint = CGPoint(x: 200, y: 220)
let heldDocument = CGPoint(x: 700, y: 520)
grid.items = [GridSelectionItem(id: first, rect: CGRect(x: 660, y: 490, width: 100, height: 60)),
              GridSelectionItem(id: second, rect: CGRect(x: 800, y: 600, width: 100, height: 60))]
grid.updateSelection([first, second])
precondition(grid.handlePointerEvent(event(.leftMouseDown, heldPoint)))
precondition(grid.handlePointerEvent(event(.leftMouseDragged, CGPoint(x: 699, y: 599))))
let firstMoveCount = edgeMoves.count
for _ in 0..<20 { grid.advanceSelectionScroll(elapsed: 1.0/60) }
precondition(inner.contentView.bounds.minX > 680 && outer.contentView.bounds.minY > 480,
             "holding an item at the bottom-right edge scrolls both axes without new events")
precondition(itemMoveStarts == 1 && edgeMoves.count > firstMoveCount && grid.selected == [first, second],
             "edge scrolling keeps the multi-item drag active without collapsing selection")
let edgeMove = edgeMoves.last!
precondition(edgeMove.0 == first && !edgeMove.3 &&
             abs(edgeMove.1.width - (699 + inner.contentView.bounds.minX - heldDocument.x)) < 0.001 &&
             abs(edgeMove.2 - (599 + outer.contentView.bounds.minY)) < 0.001,
             "item movement incorporates both native offsets instead of lagging behind the pointer")
precondition(grid.handlePointerEvent(event(.leftMouseDragged, CGPoint(x: 1, y: 72))))
let beforeReverse = grid.frame.origin
for _ in 0..<20 { grid.advanceSelectionScroll(elapsed: 1.0/60) }
precondition(grid.frame.origin.x < beforeReverse.x - 180 && grid.frame.origin.y < beforeReverse.y - 180,
             "the same held item scrolls left and up")
precondition(grid.handlePointerEvent(event(.leftMouseDragged, CGPoint(x: 350, y: 300))))
let stoppedEdgeOrigin = grid.frame.origin
for _ in 0..<10 { grid.advanceSelectionScroll(elapsed: 1.0/60) }
precondition(grid.frame.origin == stoppedEdgeOrigin, "item scrolling stops away from edges")
precondition(grid.handlePointerEvent(event(.leftMouseUp, CGPoint(x: 350, y: 300))))
let committedEdgeMove = edgeMoves.last!
precondition(committedEdgeMove.3 &&
             abs(committedEdgeMove.1.width - (350 + inner.contentView.bounds.minX - heldDocument.x)) < 0.001 &&
             abs(committedEdgeMove.2 - (300 + outer.contentView.bounds.minY)) < 0.001,
             "release commits the displayed destination with its scrolled document anchor")
let edgeMovesAfterCommit = edgeMoves.count
for _ in 0..<10 { grid.advanceSelectionScroll(elapsed: 1.0/60) }
precondition(grid.frame.origin == stoppedEdgeOrigin && edgeMoves.count == edgeMovesAfterCommit,
             "release stops the edge timer")
// Updating the model's movement lock while held must not continue scrolling.
inner.contentView.scroll(to: CGPoint(x: 500, y: 0)); outer.contentView.scroll(to: CGPoint(x: 0, y: 300))
precondition(grid.handlePointerEvent(event(.leftMouseDown, heldPoint)))
precondition(grid.handlePointerEvent(event(.leftMouseDragged, CGPoint(x: 699, y: 599))))
grid.items = [GridSelectionItem(id: first, rect: CGRect(x: 660, y: 490, width: 100, height: 60), movable: false)]
let lockedEdgeOrigin = grid.frame.origin
grid.advanceSelectionScroll(elapsed: 1.0/60)
precondition(grid.frame.origin == lockedEdgeOrigin && edgeMoves.last!.2.isNaN,
             "locking during edge scroll cancels the item preview without committing a move")
precondition(grid.handlePointerEvent(event(.leftMouseUp, CGPoint(x: 699, y: 599))))
// Merely pressing a locked item at an edge must not start scrolling either.
grid.items = [GridSelectionItem(id: first, rect: CGRect(x: 1160, y: 860, width: 60, height: 60), movable: false)]
precondition(grid.handlePointerEvent(event(.leftMouseDown, CGPoint(x: 680, y: 580))))
precondition(grid.handlePointerEvent(event(.leftMouseDragged, CGPoint(x: 699, y: 599))))
grid.advanceSelectionScroll(elapsed: 1.0/60)
precondition(grid.frame.origin == lockedEdgeOrigin, "a locked item never starts edge scrolling")
precondition(grid.handlePointerEvent(event(.leftMouseUp, CGPoint(x: 699, y: 599))))
grid.move = moveBeforeEdgeTests
inner.contentView.scroll(to: CGPoint(x: 780,y: 0)); outer.contentView.scroll(to: CGPoint(x: 0,y: 300))
print("GRID_ITEM_EDGE_SCROLL_FOUR_EDGES_STABLE_DOCUMENT_ANCHOR_MULTI_SELECTION_RELEASE_AND_LOCK_OK")

// A stationary pointer must follow controls moving beneath it, while repeated
// refreshes over the same target must not resend its image to WindowServer.
let stationaryItem = GridSelectionItem(id: UUID(), rect: CGRect(x: 1000, y: 550, width: 400, height: 90),
                                       name: "Stationary pointer", duration: 10)
grid.updateLayout(GridSelectionLayout(items: [stationaryItem]), pixelsPerSecond: 32)
let cursorTargets: [(CGPoint, NSCursor)] = [
    (CGPoint(x: 1002, y: 590), .resizeLeftRight),
    (CGPoint(x: 1002, y: 570), grid.pointerCursor(at: CGPoint(x: 1002, y: 570))),
    (CGPoint(x: stationaryItem.panKnobRect!.midX, y: stationaryItem.panKnobRect!.midY), .resizeUpDown),
    (CGPoint(x: stationaryItem.gainKnobRect!.midX, y: stationaryItem.gainKnobRect!.midY), .resizeUpDown),
    (CGPoint(x: stationaryItem.muteRect!.midX, y: stationaryItem.muteRect!.midY), .pointingHand)
]
for (target, expected) in cursorTargets {
    let point = CGPoint(x: 200, y: target.y - outer.contentView.bounds.minY)
    window.pointerLocation = grid.convert(point, to: nil)
    let targetOffset = target.x - point.x
    inner.contentView.scroll(to: CGPoint(x: targetOffset, y: 0))
    grid.cursorUpdate(with: event(.mouseMoved, point))
    precondition(NSCursor.current === expected, "scrolling a target beneath the stationary pointer updates its cursor")
    CursorSetProbe.calls = 0; CursorSetProbe.enabled = true
    for frame in 1...60 {
        inner.contentView.scroll(to: CGPoint(x: targetOffset + CGFloat(frame) * 0.005, y: 0))
        grid.cursorUpdate(with: event(.mouseMoved, point))
        grid.mouseMoved(with: event(.mouseMoved, point))
    }
    CursorSetProbe.enabled = false
    precondition(CursorSetProbe.calls == 0, "unchanged cursor identity sends no redundant set calls during follow")
    NSCursor.closedHand.set()
    CursorSetProbe.calls = 0; CursorSetProbe.enabled = true
    grid.cursorUpdate(with: event(.mouseMoved, point))
    CursorSetProbe.enabled = false
    precondition(NSCursor.current === expected && CursorSetProbe.calls == 1,
                 "an external cursor change is corrected even when the desired timeline cursor is unchanged")
    inner.contentView.scroll(to: CGPoint(x: targetOffset + 40, y: 0))
    let bodyPoint = CGPoint(x: point.x, y: point.y + GridSelectionItem.headerHeight + 8)
    grid.cursorUpdate(with: event(.mouseMoved, bodyPoint))
    precondition(NSCursor.current === NSCursor.arrow, "moving the target away restores the body arrow")
}
let stationaryEdgePoint = CGPoint(x: 200, y: 290)
window.pointerLocation = grid.convert(stationaryEdgePoint, to: nil)
inner.contentView.scroll(to: CGPoint(x: 802, y: 0))
grid.cursorUpdate(with: event(.mouseMoved, stationaryEdgePoint))
precondition(NSCursor.current === NSCursor.resizeLeftRight)
grid.mouseExited(with: event(.mouseMoved, CGPoint(x: -1, y: 290)))
precondition(NSCursor.current === NSCursor.arrow, "leaving the grid clears its cursor")
NSCursor.resizeUpDown.set() // The adjacent divider owns its own cursor.
window.pointerLocation = grid.convert(CGPoint(x: -1, y: 290), to: nil)
inner.contentView.scroll(to: CGPoint(x: 803, y: 0))
precondition(NSCursor.current === NSCursor.resizeUpDown, "background follow cannot override an adjacent divider")
window.pointerLocation = grid.convert(CGPoint(x: 200, y: 30), to: nil)
NSCursor.pointingHand.set() // Region/header input above the body.
inner.contentView.scroll(to: CGPoint(x: 804, y: 0))
precondition(NSCursor.current === NSCursor.pointingHand, "the region/header retains its cursor during follow")

window.pointerLocation = grid.convert(stationaryEdgePoint, to: nil)
grid.interactionBlocked = true
NSCursor.closedHand.set()
grid.cursorUpdate(with: event(.mouseMoved, stationaryEdgePoint))
precondition(NSCursor.current === NSCursor.closedHand, "a blocked grid cannot replace the modal cursor")
grid.interactionBlocked = false
NativeTimelineInputGate.shared.setBlocked(true, for: window)
grid.cursorUpdate(with: event(.mouseMoved, stationaryEdgePoint))
precondition(NSCursor.current === NSCursor.closedHand, "the window input gate also preserves the modal cursor")
NativeTimelineInputGate.shared.setBlocked(false, for: window)
let cursorSheet = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
cursorSheet.isReleasedWhenClosed = false
window.beginSheet(cursorSheet)
NSCursor.closedHand.set()
grid.cursorUpdate(with: event(.mouseMoved, stationaryEdgePoint))
precondition(NSCursor.current === NSCursor.closedHand, "an attached sheet owns its cursor")
window.endSheet(cursorSheet); cursorSheet.orderOut(nil)
grid.cursorUpdate(with: event(.mouseMoved, stationaryEdgePoint))
precondition(NSCursor.current === NSCursor.resizeLeftRight, "closing a sheet restores the live target on the next native cursor update")
// Activation can replace AppKit's actual cursor without changing the timeline
// target. Reproduce that handoff and the cursor-update event after activation.
NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: application)
NSCursor.closedHand.set()
NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: application)
grid.cursorUpdate(with: event(.mouseMoved, stationaryEdgePoint))
precondition(NSCursor.current === NSCursor.resizeLeftRight, "activation handoff consults AppKit's actual current cursor")
window.pointerLocation = nil
method_exchangeImplementations(cursorSetMethod, cursorProbeMethod)
print("GRID_CURSOR_FOLLOW_DEDUP_ACTUAL_IDENTITY_RECOVERY_TARGET_DRIFT_NEIGHBOR_MODAL_AND_ACTIVATION_OK")

// Item edges and mini gain knob own their drag until release, regardless of crossing another item.
grid.timelineOrigin = .zero
outer.documentView = nil; window.contentView = grid; grid.frame = NSRect(x: 0,y: 0,width: 800,height: 600)
grid.items = [GridSelectionItem(id: first, rect: CGRect(x: 100,y: 100,width: 120,height: 60))]
var resized: [(Bool,Bool)] = []
grid.resize = { _,left,_,ended in resized.append((left,ended)) }
for points in [(CGPoint(x: 102,y: 130),CGPoint(x: 80,y: 130)),(CGPoint(x: 218,y: 130),CGPoint(x: 260,y: 130))] {
    _ = grid.handlePointerEvent(event(.leftMouseDown,points.0))
    _ = grid.handlePointerEvent(event(.leftMouseDragged,points.1))
    _ = grid.handlePointerEvent(event(.leftMouseUp,points.1))
}
precondition(resized.count == 4 && resized[0].0 && !resized[2].0 && resized[3].1)
precondition(abs(grid.items[0].gainKnobRect!.minX - grid.items[0].rect.minX - 2 * GridSelectionItem.headerScale) < 0.000001,
             "header controls start near the left edge with the repeat notch below")
let edgeSeeksBefore = seeks.count
for x in [101.0, 219.0] {
    _ = grid.handlePointerEvent(event(.leftMouseDown, CGPoint(x: x, y: 130)))
    _ = grid.handlePointerEvent(event(.leftMouseUp, CGPoint(x: x, y: 130)))
    precondition(seeks.last == x, "stationary edge clicks seek without trimming")
    precondition(grid.pointerCursor(at: CGPoint(x: x, y: 130)) === NSCursor.resizeLeftRight,
                 "the same edge target that trims must always show the resize cursor")
}
precondition(seeks.count == edgeSeeksBefore + 2)
precondition(grid.pointerCursor(at: CGPoint(x: grid.items[0].muteRect!.midX, y: grid.items[0].muteRect!.midY)) === NSCursor.pointingHand)
let edgeResizesBefore = resized.count
for points in [(CGPoint(x: 101,y: 106),CGPoint(x: 80,y: 106)),
               (CGPoint(x: 95,y: 106),CGPoint(x: 80,y: 106)),
               (CGPoint(x: 225,y: 106),CGPoint(x: 240,y: 106))] {
    _ = grid.handlePointerEvent(event(.leftMouseDown, points.0))
    _ = grid.handlePointerEvent(event(.leftMouseDragged, points.1))
    _ = grid.handlePointerEvent(event(.leftMouseUp, points.1))
}
precondition(resized.count == edgeResizesBefore + 6 && resized[edgeResizesBefore].0 && !resized.last!.0,
             "item edges resize from the header and from a narrow grip just outside the item")
var gains: [Double] = []
grid.gain = { _,value,_ in gains.append(value) }
grid.items[0].rect.size.width = 200
let gainX = grid.items[0].gainKnobRect!.midX
_ = grid.handlePointerEvent(event(.leftMouseDown,CGPoint(x: gainX,y: 106)))
_ = grid.handlePointerEvent(event(.leftMouseDragged,CGPoint(x: gainX,y: 226)))
_ = grid.handlePointerEvent(event(.leftMouseUp,CGPoint(x: gainX,y: 226)))
precondition(gains.count == 2 && gains.last == 0, "gain knob reaches silence without moving the item")
print("GRID_ITEM_EDGES_AND_GAIN_KNOB_GESTURE_OWNERSHIP_OK")

// Continuous motion updates the original item only; one release commits the gain.
grid.items = [GridSelectionItem(id: first, rect: CGRect(x: 100,y: 100,width: 200,height: 80)),
              GridSelectionItem(id: second, rect: CGRect(x: 100,y: 180,width: 200,height: 80))]
var gainMotions: [(UUID,Double,Bool)] = []
var unexpectedMoves = 0
grid.gain = { gainMotions.append(($0,$1,$2)) }
grid.move = { _,_,_,_ in unexpectedMoves += 1 }
_ = grid.handlePointerEvent(event(.leftMouseDown,CGPoint(x: gainX,y: 106)))
for step in 1...100 {
    _ = grid.handlePointerEvent(event(.leftMouseDragged,CGPoint(x: gainX,y: 106+Double(step))))
}
_ = grid.handlePointerEvent(event(.leftMouseUp,CGPoint(x: gainX,y: 206)))
precondition(!gainMotions.isEmpty && gainMotions.allSatisfy { $0.0 == first }, "gain ownership stays on the original clip while crossing another item")
precondition(gainMotions.filter { $0.2 }.count == 1 && unexpectedMoves == 0, "gain commits once without moving clips")
precondition(gainMotions.last!.1 == 0, "continuous gain motion reaches silence")
grid.items[0].gain = 0
let knob = grid.items[0].gainKnobRect!
_ = grid.handlePointerEvent(event(.leftMouseDown,CGPoint(x: knob.midX,y: knob.midY)))
_ = grid.handlePointerEvent(event(.leftMouseDragged,CGPoint(x: knob.midX,y: knob.midY-(60.0/(AudioClip.maximumGainDecibels + 60)*120))))
_ = grid.handlePointerEvent(event(.leftMouseUp,CGPoint(x: knob.midX,y: knob.midY-(60.0/(AudioClip.maximumGainDecibels + 60)*120))))
precondition(abs(gainMotions.last!.1-1) < 0.000001, "the next drag starts at the new saved gain and returns to 0 dB")
print("GRID_CONTINUOUS_GAIN_SINGLE_COMMIT_AND_UPDATED_DRAG_ANCHOR_OK")

// Header buttons use their whole painted rectangle and never move or seek the item.
var effects: [UUID] = [], muted: [UUID] = []
grid.fx = { id,_ in effects.append(id) }; grid.mute = { muted.append($0) }
let header = grid.items[0]
for rectangle in [header.fxRect!,header.muteRect!] {
    for point in [CGPoint(x: rectangle.minX+0.5,y: rectangle.minY+0.5),CGPoint(x: rectangle.maxX-0.5,y: rectangle.maxY-0.5)] {
        let effectsBefore = effects.count, mutedBefore = muted.count
        _ = grid.handlePointerEvent(event(.leftMouseDown,point))
        precondition(effects.count == effectsBefore && muted.count == mutedBefore, "header controls wait until mouse-up")
        _ = grid.handlePointerEvent(event(.leftMouseUp,point))
    }
}
precondition(effects == [first,first] && muted == [first,first] && unexpectedMoves == 0)
let effectsBeforeCancellation = effects.count, mutedBeforeCancellation = muted.count
for rectangle in [header.fxRect!,header.muteRect!] {
    let center = CGPoint(x: rectangle.midX,y: rectangle.midY)
    _ = grid.handlePointerEvent(event(.leftMouseDown,center))
    _ = grid.handlePointerEvent(event(.leftMouseUp,CGPoint(x: rectangle.maxX+2,y: rectangle.midY)))
    _ = grid.handlePointerEvent(event(.leftMouseDown,center))
    _ = grid.handlePointerEvent(event(.leftMouseDragged,CGPoint(x: center.x+4,y: center.y)))
    _ = grid.handlePointerEvent(event(.leftMouseDragged,center))
    _ = grid.handlePointerEvent(event(.leftMouseUp,center))
}
precondition(effects.count == effectsBeforeCancellation && muted.count == mutedBeforeCancellation && unexpectedMoves == 0, "outside releases and small drags cancel without activating another item")
for rectangle in [header.fxRect!, header.muteRect!] {
    let center = CGPoint(x: rectangle.midX, y: rectangle.midY)
    precondition(grid.handlePointerEvent(event(.leftMouseDown, center)))
    NativeTimelineInputGate.shared.cancelPendingClicks(for: window)
    precondition(grid.handlePointerEvent(event(.leftMouseUp, center)))
}
precondition(effects.count == effectsBeforeCancellation && muted.count == mutedBeforeCancellation,
             "held-left wheel pan consumes the release without activating a pending FX or mute button")
let testSheet = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 120,height: 80),styleMask: [.titled],backing: .buffered,defer: false)
testSheet.isReleasedWhenClosed = false
var sheetOpenings = 0
grid.fx = { id,_ in precondition(id == first); sheetOpenings += 1; window.beginSheet(testSheet) }
let fxCenter = CGPoint(x: header.fxRect!.midX,y: header.fxRect!.midY)
precondition(grid.handlePointerEvent(event(.leftMouseDown,fxCenter)) && window.attachedSheet == nil)
precondition(grid.handlePointerEvent(event(.leftMouseUp,fxCenter)) && window.attachedSheet === testSheet && sheetOpenings == 1, "the FX opener consumes the release even when its callback immediately opens a sheet")
window.endSheet(testSheet); testSheet.orderOut(nil)
precondition(!grid.handlePointerEvent(event(.leftMouseUp,fxCenter)) && sheetOpenings == 1, "a completed header press cannot activate twice")
grid.fx = { id,_ in effects.append(id) }
print("GRID_ITEM_HEADER_ACTIONS_ON_RELEASE_CANCEL_AND_SHEET_EVENT_CONSUMPTION_OK")
var bypassClicks: [Bool] = []
grid.fx = { id,bypass in precondition(id == first); bypassClicks.append(bypass) }
for modifiers: NSEvent.ModifierFlags in [[], .option] {
    _ = grid.handlePointerEvent(event(.leftMouseDown,fxCenter,modifiers: modifiers))
    _ = grid.handlePointerEvent(event(.leftMouseUp,fxCenter,modifiers: modifiers))
}
precondition(bypassClicks == [false,true], "Option-click toggles the whole item chain without opening its editor")
print("GRID_ITEM_FX_OPTION_CLICK_ALL_EFFECTS_BYPASS_OK")
let beforeReset = gainMotions.count
_ = grid.handlePointerEvent(event(.leftMouseDown,CGPoint(x: knob.midX,y: knob.midY),clicks: 2))
_ = grid.handlePointerEvent(event(.leftMouseUp,CGPoint(x: knob.midX,y: knob.midY),clicks: 2))
precondition(gainMotions.count == beforeReset+1 && gainMotions.last!.1 == 1 && gainMotions.last!.2, "double click resets the mini knob to 0 dB once")
let small = GridSelectionItem(id: UUID(),rect: CGRect(x: 0,y: 0,width: 25,height: 30))
precondition(small.fxRect == nil && small.gainKnobRect == nil && small.titleInset <= small.rect.width, "controls collapse before item titles overflow")
print("GRID_ITEM_FX_MUTE_HIT_AREAS_AND_MINI_KNOB_RESET_OK")

let overviewItem = GridSelectionItem(id: UUID(), rect: CGRect(x: 100, y: 100, width: 65, height: 50), name: "Rhodes")
grid.updateLayout(GridSelectionLayout(items: [overviewItem], timeCoordinates: false), pixelsPerSecond: 10)
grid.updateSelection([])
let overviewMutePoint = CGPoint(x: 112, y: 108)
let mutedBeforeOverview = muted.count
_ = grid.handlePointerEvent(event(.leftMouseDown, overviewMutePoint))
_ = grid.handlePointerEvent(event(.leftMouseUp, overviewMutePoint))
precondition(grid.selected == [overviewItem.id] && muted.count == mutedBeforeOverview,
             "At distant zoom, a title click selects the item before the mute target becomes available")
_ = grid.handlePointerEvent(event(.leftMouseDown, overviewMutePoint))
_ = grid.handlePointerEvent(event(.leftMouseUp, overviewMutePoint))
precondition(muted.last == overviewItem.id && muted.count == mutedBeforeOverview + 1)
var titleOnly = overviewItem
titleOnly.headerMode = .titleOnly
precondition(titleOnly.titleInset == 2 && titleOnly.muteRect == nil && titleOnly.gainKnobRect == nil &&
             titleOnly.fxRect == nil, "The name occupies the header of an unselected item at distant zoom")

let zoomHeader = GridSelectionItem(id: UUID(), rect: CGRect(x: 200, y: 110, width: 350, height: 50), name: "Track")
let zoomLayout = GridSelectionLayout(items: [zoomHeader], timeCoordinates: false)
func headerCursor(_ rect: CGRect, at scale: CGFloat) -> NSCursor {
    grid.updateLayout(zoomLayout, pixelsPerSecond: scale)
    return grid.pointerCursor(at: CGPoint(x: rect.midX, y: rect.midY))
}
let volumeScale = GridSelectionItem.volumeMinimumScale
let fxPanScale = GridSelectionItem.fxAndPanMinimumScale
precondition(headerCursor(zoomHeader.gainKnobRect!, at: volumeScale.nextDown) != .resizeUpDown &&
             headerCursor(zoomHeader.gainKnobRect!, at: volumeScale) == .resizeUpDown,
             "The first desktop zoom point exposes only the volume knob")
precondition(headerCursor(zoomHeader.fxRect!, at: fxPanScale.nextDown) != .pointingHand &&
             headerCursor(zoomHeader.panKnobRect!, at: fxPanScale.nextDown) != .resizeUpDown &&
             headerCursor(zoomHeader.fxRect!, at: fxPanScale) == .pointingHand &&
             headerCursor(zoomHeader.panKnobRect!, at: fxPanScale) == .resizeUpDown,
             "FX and Pan start together at the second desktop zoom point")
print("GRID_ITEM_CONTROLS_USE_SEPARATE_ZOOM_THRESHOLDS_OK")

let textID = UUID()
grid.items = [GridSelectionItem(id: textID, rect: CGRect(x: 100,y: 100,width: 120,height: 60), editable: false, contextActions: false, textEditable: true)]
let textItem = grid.items[0]
precondition(textItem.muteRect == nil && textItem.fxRect == nil && textItem.gainKnobRect == nil && textItem.editRect == nil)
var editedText: [UUID] = []
grid.editText = { editedText.append($0) }
let editCenter = CGPoint(x: textItem.rect.midX,y: textItem.rect.midY)
_ = grid.handlePointerEvent(event(.leftMouseDown,editCenter))
_ = grid.handlePointerEvent(event(.leftMouseUp,editCenter))
precondition(editedText.isEmpty, "Single click selects without opening the text editor")
_ = grid.handlePointerEvent(event(.leftMouseDown,editCenter,clicks: 2))
_ = grid.handlePointerEvent(event(.leftMouseUp,editCenter,clicks: 2))
precondition(editedText == [textID], "Double-click opens the text editor exactly once")
print("GRID_TEXT_ITEM_DOUBLE_CLICK_EDIT_OK")
grid.interactionBlocked = true
let seeksWhileEditing = seeks.count
precondition(!grid.handlePointerEvent(event(.leftMouseDown,CGPoint(x: 320,y: 220))))
precondition(!grid.handlePointerEvent(event(.leftMouseUp,CGPoint(x: 320,y: 220))))
precondition(seeks.count == seeksWhileEditing, "floating text and track editors receive clicks without the timeline seeking behind them")
grid.interactionBlocked = false
print("GRID_FLOATING_EDITOR_POINTER_EVENTS_PASS_TO_EDITOR_OK")

let inputGate = NativeTimelineInputGate.shared
let gateView = NativeTimelineModalGateView(frame: .zero)
grid.addSubview(gateView)
let seeksBeforeGate = seeks.count
gateView.blocked = true
precondition(inputGate.isBlocked(window))
precondition(!grid.handlePointerEvent(event(.leftMouseDown,CGPoint(x: 320,y: 220))))
precondition(!grid.handlePointerEvent(event(.rightMouseDown,editCenter)))
precondition(!grid.handlePointerEvent(event(.rightMouseUp,editCenter)))
precondition(seeks.count == seeksBeforeGate, "a native window gate blocks pointer actions without an environment update")
gateView.blocked = false
_ = grid.handlePointerEvent(event(.leftMouseDown,editCenter))
gateView.blocked = true
gateView.blocked = false
precondition(!grid.handlePointerEvent(event(.leftMouseUp,editCenter)) && editedText == [textID], "a modal cancels a latent header press before reopening")
gateView.blocked = true
let otherWindow = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 100,height: 100),styleMask: [.titled],backing: .buffered,defer: false)
precondition(!inputGate.isBlocked(otherWindow), "blocking one document never blocks another window")
gateView.removeFromSuperview()
precondition(!inputGate.isBlocked(window), "removing the modal gate releases its window")
print("GRID_NATIVE_MODAL_GATE_POINTER_CANCEL_WINDOW_ISOLATION_AND_REMOVAL_OK")

// Timecode exposes only edge duration changes; it has no controls, menu or move gesture.
let timecode = UUID()
grid.items = [GridSelectionItem(id: timecode, rect: CGRect(x: 100,y: 100,width: 120,height: 60),
                                editable: false, movable: false, contextActions: false)]
precondition(grid.items[0].muteRect == nil && grid.items[0].fxRect == nil && grid.items[0].gainKnobRect == nil)
var timecodeResizes: [(Bool,Bool)] = []
grid.resize = { id,left,_,ended in precondition(id == timecode); timecodeResizes.append((left,ended)) }
let movesBeforeTimecode = unexpectedMoves
for pair in [(CGPoint(x: 102,y: 130),CGPoint(x: 80,y: 130)),(CGPoint(x: 218,y: 130),CGPoint(x: 260,y: 130))] {
    _ = grid.handlePointerEvent(event(.leftMouseDown,pair.0))
    _ = grid.handlePointerEvent(event(.leftMouseDragged,pair.1))
    _ = grid.handlePointerEvent(event(.leftMouseUp,pair.1))
}
precondition(timecodeResizes.count == 4 && timecodeResizes[0].0 && !timecodeResizes[2].0)
_ = grid.handlePointerEvent(event(.leftMouseDown,CGPoint(x: 150,y: 130)))
_ = grid.handlePointerEvent(event(.leftMouseDragged,CGPoint(x: 180,y: 200)))
_ = grid.handlePointerEvent(event(.leftMouseUp,CGPoint(x: 180,y: 200)))
precondition(unexpectedMoves == movesBeforeTimecode, "Timecode cannot move out of its region")
_ = grid.handlePointerEvent(event(.rightMouseDown,CGPoint(x: 150,y: 130)))
_ = grid.handlePointerEvent(event(.rightMouseUp,CGPoint(x: 150,y: 130)))
precondition(grid.selected == [timecode] && window.attachedSheet == nil, "Timecode right click selects without showing a context menu")
print("GRID_TIMECODE_BOTH_EDGES_ONLY_NO_MOVE_CONTROLS_OR_MENU_OK")

let boostedItem = GridSelectionItem(id: UUID(), rect: CGRect(x: 0, y: 0, width: 200, height: 60), gain: 1)
precondition(abs(boostedItem.draggingGain(by: -120) - AudioClip.maximumGain) < 0.000001, "item knob reaches +30 dB")
precondition(GridSelectionItem(id: UUID(), rect: .zero, gain: pow(10,24.0/20)).gainPosition == 1)
print("GRID_ITEM_GAIN_PLUS24_DB_AND_SILENCE_OK")

// A grid click must retire text-editing/Setlist focus before keyboard routing.
let staleEditor = NSTextField(frame: NSRect(x: 0, y: 0, width: 30, height: 20))
grid.addSubview(staleEditor)
window.makeFirstResponder(staleEditor)
_ = grid.handlePointerEvent(event(.leftMouseDown, CGPoint(x: 150, y: 130)))
_ = grid.handlePointerEvent(event(.leftMouseUp, CGPoint(x: 150, y: 130)))
precondition(window.firstResponder === grid && window.firstResponder is any TimelineGridKeyboardTarget, "Item clicks claim keyboard focus for Delete even after editing text")
window.makeFirstResponder(staleEditor)
drag(CGPoint(x: 90, y: 90), CGPoint(x: 250, y: 180))
precondition(window.firstResponder === grid, "Marquee selection claims Delete focus as well")
staleEditor.removeFromSuperview()
print("GRID_ITEM_AND_MARQUEE_SELECTION_CLAIM_DELETE_FOCUS_OK")

_ = grid.handlePointerEvent(event(.leftMouseDown, CGPoint(x: 150, y: 130)))
precondition(grid.heldItemGuide != nil, "item boundary guides appear on press, before drag threshold")
_ = grid.handlePointerEvent(event(.leftMouseUp, CGPoint(x: 150, y: 130)))
precondition(grid.heldItemGuide == nil, "release removes both guides")
_ = grid.handlePointerEvent(event(.leftMouseDown, CGPoint(x: 150, y: 130)))
grid.timelineInputGateChanged(blocked: true)
precondition(grid.heldItemGuide == nil, "modal cancellation removes guides without waiting for mouse-up")
print("GRID_ITEM_GUIDES_PRESS_RELEASE_AND_MODAL_CANCELLATION_OK")

let longHeader = GridSelectionItem(id: UUID(), rect: CGRect(x: 100, y: 100, width: 10000, height: 60), name: "LONG ITEM")
precondition(GridSelectionItem.headerFontSize == GridSelectionItem.headerReadoutFontSize,
    "Item name and rate share the compact pan/volume font")
let nameWidth = ("LONG ITEM" as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: GridSelectionItem.headerFontSize, weight: .semibold)]).width
for left in [0.0, 500.0, 5000.0, 9800.0] {
    let viewport = CGRect(x: left, y: 0, width: 800, height: 600)
    let displayed = longHeader.visibleLeftHeader(in: viewport, titleWidth: nameWidth)
    let visible = longHeader.rect.intersection(viewport)
    precondition(abs(displayed.headerRect.minX - visible.minX) < 0.001)
    precondition(displayed.headerRect.minX >= visible.minX && displayed.headerRect.maxX <= visible.maxX)
    precondition(displayed.rect == longHeader.rect, "repositioning controls never changes the item's trim edges")
}
grid.items = [longHeader]; grid.timelineOrigin = CGPoint(x: 5000, y: 0)
// Pinning is enabled only above the follow-header zoom threshold. This pixel
// layout keeps the same geometry while exercising that presentation mode.
grid.updateLayout(GridSelectionLayout(items: [longHeader]), pixelsPerSecond: 32)
let visibleHeader = longHeader.visibleLeftHeader(in: CGRect(x: 5000, y: 0, width: 800, height: 600), titleWidth: nameWidth)
var visibleMuteCount = 0
grid.mute = { id in precondition(id == longHeader.id); visibleMuteCount += 1 }
let mutePoint = CGPoint(x: visibleHeader.muteRect!.midX - 5000, y: visibleHeader.muteRect!.midY)
_ = grid.handlePointerEvent(event(.leftMouseDown, mutePoint))
_ = grid.handlePointerEvent(event(.leftMouseUp, mutePoint))
precondition(visibleMuteCount == 1, "left-pinned controls remain clickable with the original item start offscreen")
print("GRID_VISIBLE_ITEM_HEADER_LEFT_SCROLL_AND_CLICK_ALIGNMENT_OK")

// Fade handles sit below the title/control strip; the remaining edge still trims.
grid.timelineOrigin = .zero
var inactiveFadeLayout = GridSelectionItem(id: first, rect: CGRect(x: 100, y: 100, width: 400, height: 80), duration: 10)
precondition(inactiveFadeLayout.fadeHandleRect(true) == nil && inactiveFadeLayout.fadeHandleRect(false) == nil)
let preexistingFades = GridSelectionItem(id: second, rect: inactiveFadeLayout.rect, duration: 10, fadeIn: 1, fadeOut: 2)
precondition(preexistingFades.fadeHandleRect(true) == nil && preexistingFades.fadeShapeHandle(false, sCurve: false) == nil)
grid.itemViewOptions.insert(.fadeout)
inactiveFadeLayout.fadeControlsEnabled = true
grid.items = [inactiveFadeLayout]
let fadeLayout = grid.items[0]
for side in [true, false] {
    precondition(fadeLayout.fadeHandleRect(side)!.minY == 118, "fade grip must sit below the control strip")
}
precondition(fadeLayout.fadeSide(at: CGPoint(x: 102, y: 102)) == nil, "title/controls must never initiate fade")
precondition(fadeLayout.fadeSide(at: CGPoint(x: 498, y: 102)) == nil, "right title edge must never initiate fade")
var fades: [(Bool, Double, Bool)] = []
grid.fade = { _, left, seconds, ended in fades.append((left, seconds, ended)) }
for pair in [(CGPoint(x: 102, y: 120), CGPoint(x: 502, y: 120)),
             (CGPoint(x: 498, y: 120), CGPoint(x: 98, y: 120))] {
    _ = grid.handlePointerEvent(event(.leftMouseDown, pair.0))
    _ = grid.handlePointerEvent(event(.leftMouseDragged, pair.1))
    _ = grid.handlePointerEvent(event(.leftMouseUp, pair.1))
}
precondition(fades.count == 4 && fades[0].0 && !fades[2].0 && fades.allSatisfy { $0.1 == 10 }, "both fades can span the entire expanded item")
precondition(fades[1].2 && fades[3].2, "release commits once per fade gesture")
let fadeInPointer = grid.pointerCursor(at: CGPoint(x: 102, y: 120))
let fadeOutPointer = grid.pointerCursor(at: CGPoint(x: 498, y: 120))
precondition(fadeInPointer !== NSCursor.crosshair && fadeInPointer !== fadeOutPointer)
precondition(fadeLayout.fadeSide(at: CGPoint(x: 111, y: 127)) == nil, "fade hotspot stays near its grip")
precondition(fadeLayout.fadeSide(at: CGPoint(x: 489, y: 127)) == nil, "fade-out hotspot stays near its grip")
precondition(fadeInPointer.image.size == NSSize(width: 16, height: 16) && fadeOutPointer.image.size == NSSize(width: 16, height: 16))
precondition(grid.pointerCursor(at: CGPoint(x: 102, y: 130)) === NSCursor.resizeLeftRight)
grid.updateSelection([])
precondition(grid.hitTest(grid.convert(CGPoint(x: 102, y: 130), to: grid.superview)) === grid,
             "the grid body must own native cursor updates rather than falling through to the hosting view")
precondition(grid.hitTest(grid.convert(CGPoint(x: 102, y: 40), to: grid.superview)) == nil,
             "ruler input remains outside the body hit target")
grid.mouseEntered(with: event(.mouseMoved, CGPoint(x: 102, y: 130)))
precondition(NSCursor.current == NSCursor.resizeLeftRight && grid.selected.isEmpty,
             "unselected item edges expose a native resize cursor immediately")
grid.resetCursorRects()
NSCursor.arrow.set() // Standard AppKit cursor-rectangle processing can restore the default.
grid.cursorUpdate(with: event(.mouseMoved, CGPoint(x: 498, y: 130)))
precondition(NSCursor.current == NSCursor.resizeLeftRight,
             "right edges keep the resize cursor after AppKit cursor-rect resets")
grid.mouseMoved(with: event(.mouseMoved, CGPoint(x: 102, y: 120)))
precondition(NSCursor.current == fadeInPointer,
             "below-header fades use their distinct cursor instead of the trim cursor")
print("GRID_FADE_CORNERS_FULL_ITEM_LENGTH_PREVIEW_COMMIT_AND_EDGE_CURSOR_OK")
var fineChanges: [(Bool, Bool, Double, Bool)] = []
grid.fadeShape = { _, left, shape, value, ended in fineChanges.append((left,shape,value,ended)) }
for midi in [false,true] {
    grid.items = [GridSelectionItem(id: first, rect: CGRect(x: 100,y: 100,width: 400,height: 80), duration: 10, fadeIn: 4, fadeOut: 4)]
    grid.items[0].midiEditable = midi
    for left in [true,false] { for shape in [false,true] {
        fineChanges.removeAll()
        let grip = grid.items[0].fadeShapeHandle(left,sCurve:shape)!
        let point = CGPoint(x:grip.midX,y:grip.midY), end = CGPoint(x:grip.midX+(left ? -16 : 16),y:grip.midY)
        _ = grid.handlePointerEvent(event(.leftMouseDown,point))
        _ = grid.handlePointerEvent(event(.leftMouseDragged,end))
        _ = grid.handlePointerEvent(event(.leftMouseUp,end))
        precondition(fineChanges.count==2 && !fineChanges[0].3 && fineChanges[1].3)
        precondition(fineChanges.allSatisfy { $0.0==left && $0.1==shape && abs($0.2-(shape ? 0.8 : -0.2))<1e-8 })
        fineChanges.removeAll()
        _ = grid.handlePointerEvent(event(.leftMouseDown,point,clicks:2))
        _ = grid.handlePointerEvent(event(.leftMouseUp,point,clicks:2))
        precondition(fineChanges.count==1 && fineChanges[0].2==(shape ? 1 : 0) && fineChanges[0].3)
    } }
}
print("GRID_FINE_FADE_AUDIO_MIDI_PREVIEW_SINGLE_COMMIT_DOUBLE_CLICK_RESET_OK")


// The same immutable scene must support consecutive zoom scales without
// rebuilding all item rectangles, including fixed-width minimum-size items.
let indexedID = UUID(), microscopicID = UUID()
let timedItems = [
    GridSelectionItem(id: indexedID, rect: CGRect(x: 10, y: 100, width: 40, height: 80), name: "INDEXED ITEM", duration: 40),
    GridSelectionItem(id: microscopicID, rect: CGRect(x: 60, y: 220, width: 0.00001, height: 58), duration: 0.00001)
]
let indexedLayout = GridSelectionLayout(items: timedItems, timeCoordinates: true)
for scale in [1.0, 8.0, 12.0, 0.001, 20000.0] {
    grid.updateLayout(indexedLayout, pixelsPerSecond: scale)
    let projected = indexedLayout.projectedItem(at: 0, pixelsPerSecond: scale)
    precondition(projected.rect == CGRect(x: 10 * scale + 1, y: 100, width: max(2, 40 * scale - 2), height: 80))
    let tiny = indexedLayout.projectedItem(at: 1, pixelsPerSecond: scale)
    let tip = CGRect(x: tiny.rect.maxX - 0.1, y: 230, width: 0.01, height: 1)
    precondition(indexedLayout.candidates(in: tip, pixelsPerSecond: scale).contains(1), "culling includes the fixed minimum pixel width even far beyond the source duration")
}
var indexedResizes: [(Bool, CGFloat, Bool)] = []
grid.resize = { id, left, delta, ended in precondition(id == indexedID); indexedResizes.append((left, delta, ended)) }
grid.updateLayout(indexedLayout, pixelsPerSecond: 12)
precondition(grid.pointerCursor(at: CGPoint(x: 121, y: 140)) === NSCursor.resizeLeftRight)
_ = grid.handlePointerEvent(event(.leftMouseDown, CGPoint(x: 121, y: 140)))
_ = grid.handlePointerEvent(event(.leftMouseDragged, CGPoint(x: 141, y: 140)))
_ = grid.handlePointerEvent(event(.leftMouseUp, CGPoint(x: 141, y: 140)))
precondition(indexedResizes.count == 2 && indexedResizes.allSatisfy { $0.0 && $0.1 == 20 } && indexedResizes.last!.2,
             "trim hit testing and deltas use the latest zoom while metadata remains shared")
grid.updateLayout(indexedLayout, pixelsPerSecond: 8)
drag(CGPoint(x: 75, y: 95), CGPoint(x: 402, y: 185))
precondition(grid.selected == [indexedID], "marquee after a zoom uses projected item bounds")
// The preceding marquee uses a zoom below the pinning threshold. Zoom in
// before checking controls whose item's original start is offscreen.
grid.updateLayout(indexedLayout, pixelsPerSecond: 32)
grid.timelineOrigin = CGPoint(x: 480, y: 0)
let indexedVisible = indexedLayout.projectedItem(at: 0, pixelsPerSecond: 32)
    .visibleLeftHeader(in: CGRect(x: 480, y: 0, width: 800, height: 600), titleWidth: 100)
var indexedMuteCount = 0
grid.mute = { id in precondition(id == indexedID); indexedMuteCount += 1 }
let indexedMutePoint = CGPoint(x: indexedVisible.muteRect!.midX - 480, y: indexedVisible.muteRect!.midY)
_ = grid.handlePointerEvent(event(.leftMouseDown, indexedMutePoint))
_ = grid.handlePointerEvent(event(.leftMouseUp, indexedMutePoint))
precondition(indexedMuteCount == 1, "the indexed long item's controls stay pinned and clickable after a native viewport move")
grid.timelineOrigin = .zero
print("GRID_INDEXED_ITEM_ZOOM_MARQUEE_TRIM_MINIMUM_WIDTH_AND_PINNED_CONTROLS_OK")

// Compare the spatial index with the brute-force geometry oracle across
// overlapping clips, unsorted source order, different row heights and zooms.
var indexedSources: [GridSelectionItem] = []
for row in 0..<18 {
    for column in (0..<35).reversed() {
        indexedSources.append(GridSelectionItem(id: UUID(), rect: CGRect(x: Double(column) * 4.3,
            y: Double(row) * 37, width: column % 5 == 0 ? 30 : 3, height: 28 + Double(column % 4) * 6)))
    }
}
let indexedScene = GridSelectionLayout(items: indexedSources, timeCoordinates: true)
for scale in [0.003, 0.25, 12.3, 1000.0] {
    for step in 0..<35 {
        let area = CGRect(x: Double(step) * 1.3 * scale, y: Double(step) * 11.5, width: 51, height: 63)
        let actual = indexedScene.candidates(in: area, pixelsPerSecond: scale).filter {
            indexedScene.projectedItem(at: $0, pixelsPerSecond: scale).rect.intersects(area)
        }
        let expected = indexedSources.indices.filter {
            indexedScene.projectedItem(at: $0, pixelsPerSecond: scale).rect.intersects(area)
        }
        precondition(Set(actual) == Set(expected), "the index cannot cull a visible or selectable item")
        precondition(actual == expected, "overlapping items keep their original per-row interaction order")
    }
}
print("GRID_SPATIAL_INDEX_MATCHES_BRUTE_FORCE_OVERLAP_AND_ZOOM_ORACLE_OK")

let menuGrid = GridSelectionView(frame: CGRect(x: 0, y: 0, width: 500, height: 300))
let contextAudibleID = UUID(), contextMutedID = UUID(), contextVideoID = UUID(), contextTextID = UUID()
menuGrid.items = [
    GridSelectionItem(id: contextAudibleID, rect: CGRect(x: 0, y: 0, width: 100, height: 30)),
    GridSelectionItem(id: contextMutedID, rect: CGRect(x: 0, y: 40, width: 100, height: 30), muted: true),
    GridSelectionItem(id: contextVideoID, rect: CGRect(x: 0, y: 80, width: 100, height: 30), editable: false, audioExportable: false),
    GridSelectionItem(id: contextTextID, rect: CGRect(x: 0, y: 120, width: 100, height: 30), editable: false, contextActions: false, audioExportable: false)
]
menuGrid.updateSelection([contextAudibleID, contextMutedID, contextVideoID, contextTextID])
var exported = Set<UUID>(), toggled: [UUID] = []
menuGrid.export = { exported = $0 }; menuGrid.mute = { toggled.append($0) }
func invoke(_ menu: NSMenu, _ name: String) {
    let item = menu.items.first { $0.action == NSSelectorFromString(name) }!
    precondition(item.isEnabled)
    precondition(NSApp.sendAction(item.action!, to: item.target, from: item))
}
let mixedMenu = menuGrid.itemContextMenu(for: contextTextID)
precondition(mixedMenu.items.last?.action == NSSelectorFromString("exportSelection"))
invoke(mixedMenu, "exportSelection")
precondition(exported == [contextAudibleID, contextMutedID], "special items cannot enter audio export, even when right-clicked inside a mixed selection")
invoke(mixedMenu, "muteSelection")
precondition(toggled == [contextAudibleID], "mixed mute states become muted, without unmuting an already muted item")
menuGrid.updateSelection([contextMutedID]); toggled = []
invoke(menuGrid.itemContextMenu(for: contextMutedID), "muteSelection")
precondition(toggled == [contextMutedID], "a muted selection can be unmuted")
menuGrid.updateSelection([contextVideoID, contextTextID])
precondition(menuGrid.itemContextMenu(for: contextVideoID).items.last?.isEnabled == false, "no audio means no export")
print("ITEM_CONTEXT_MUTE_UNMUTE_AND_LAST_EXPORT_FILTER_MIXED_SELECTION_OK")

menuGrid.updateSelection([contextAudibleID])
var separatedItem: UUID?
menuGrid.canSeparateAudio = { $0 == contextAudibleID }
menuGrid.separateAudio = { separatedItem = $0 }
let audioContext = menuGrid.itemContextMenu(for: contextAudibleID)
precondition(audioContext.items.contains { $0.action == NSSelectorFromString("separateContextAudio") })
invoke(audioContext, "separateContextAudio")
precondition(separatedItem == contextAudibleID)
precondition(audioContext.items.last?.action == NSSelectorFromString("exportSelection"))
menuGrid.updateSelection([contextAudibleID, contextMutedID])
precondition(!menuGrid.itemContextMenu(for: contextAudibleID).items.contains { $0.action == NSSelectorFromString("separateContextAudio") })
menuGrid.updateSelection([contextVideoID])
precondition(!menuGrid.itemContextMenu(for: contextVideoID).items.contains { $0.action == NSSelectorFromString("separateContextAudio") })
print("SEPARATION_SINGLE_AUDIO_ONLY_CONTEXT_AND_EXPORT_REMAINS_LAST_OK")

menuGrid.fileLocation = { $0 == contextAudibleID ? URL(fileURLWithPath: "/tmp/Source.wav") : nil }
var durationRequest: Set<UUID> = []
menuGrid.resetDuration = { durationRequest = $0 }
menuGrid.updateSelection([contextAudibleID, contextMutedID])
let durationMenu = menuGrid.itemContextMenu(for: contextAudibleID)
precondition(durationRequest.isEmpty, "Building the menu must not reset an item")
invoke(durationMenu, "resetDurationSelection")
precondition(durationRequest == [contextAudibleID,contextMutedID], "The menu requests confirmation for the captured selection")
var rateRequest: Set<UUID> = []
menuGrid.configureRate = { rateRequest = $0 }
invoke(durationMenu, "configureRateSelection")
precondition(rateRequest == [contextAudibleID,contextMutedID], "Config rate must open the modal for the current selection")
menuGrid.fileLocation = { _ in nil }
print("ITEM_RESET_DURATION_MENU_REQUESTS_SELECTED_FILES_WITHOUT_IMMEDIATE_MUTATION_OK")

let contextMIDI = UUID(), contextMIDIMuted = UUID()
menuGrid.items += [
    GridSelectionItem(id: contextMIDI, rect: CGRect(x: 0, y: 160, width: 100, height: 30), audioExportable: false, midiEditable: true),
    GridSelectionItem(id: contextMIDIMuted, rect: CGRect(x: 0, y: 200, width: 100, height: 30), audioExportable: false, midiEditable: true, muted: true)
]
menuGrid.updateSelection([contextMIDI, contextMIDIMuted, contextAudibleID])
let midiContext = menuGrid.itemContextMenu(for: contextMIDI)
precondition(midiContext.items.count == 5)
precondition(midiContext.items.map(\.title) == ["Config rate", "Mute items", "Convert To Audio Mono", "Convert To Audio Stereo", "Unify items"])
invoke(midiContext, "configureRateSelection")
precondition(rateRequest == [contextMIDI, contextMIDIMuted, contextAudibleID], "MIDI Config rate must include the selected media")
let timecodeContext = UUID()
menuGrid.items.append(GridSelectionItem(id: timecodeContext, rect: CGRect(x: 0, y: 240, width: 100, height: 30), editable: false, rateEditable: true))
menuGrid.updateSelection([timecodeContext])
invoke(menuGrid.itemContextMenu(for: timecodeContext), "configureRateSelection")
precondition(rateRequest == [timecodeContext], "Generated timecode needs Config rate without an audio source file")
menuGrid.updateSelection([contextMIDI, contextMIDIMuted, contextAudibleID])
toggled = []; invoke(midiContext, "muteMIDISelection")
precondition(toggled == [contextMIDI], "MIDI context actions must preserve selected audio items")
var frozen = Set<UUID>(), frozenChannels = 0
menuGrid.freezeMIDI = { frozen = $0; frozenChannels = $1 }
for channels in [1, 2] {
    let option = midiContext.items.first { $0.tag == channels }!
    precondition(NSApp.sendAction(option.action!, to: option.target, from: option))
    precondition(frozen == [contextMIDI, contextMIDIMuted] && frozenChannels == channels)
}
menuGrid.updateSelection([contextMIDIMuted]); toggled = []
let unmuteMIDI = menuGrid.itemContextMenu(for: contextMIDIMuted)
precondition(unmuteMIDI.items.contains { $0.title == "Unmute items" })
invoke(unmuteMIDI, "muteMIDISelection")
precondition(toggled == [contextMIDIMuted])
print("MIDI_CONTEXT_ONLY_MUTE_UNMUTE_MONO_STEREO_AND_MIXED_SELECTION_FILTER_OK")

let midiWithFX = GridSelectionItem(id: UUID(), rect: CGRect(x: 100, y: 100, width: 240, height: 80), audioExportable: false, midiEditable: true, hasFX: true)
precondition(midiWithFX.fxRect != nil && !midiWithFX.fxRect!.intersects(midiWithFX.gainKnobRect!))
precondition(menuGrid.items.first(where: { $0.id == contextMIDI })!.fxRect == nil, "plain MIDI keeps its existing compact header")
menuGrid.items.append(midiWithFX)
var openedMIDIFX: [(UUID, Bool)] = []
menuGrid.fx = { openedMIDIFX.append(($0, $1)) }
invoke(menuGrid.itemContextMenu(for: midiWithFX.id), "openContextFX")
precondition(openedMIDIFX.count == 1 && openedMIDIFX[0].0 == midiWithFX.id && !openedMIDIFX[0].1)
grid.items = [midiWithFX]
grid.fx = { openedMIDIFX.append(($0, $1)) }
let midiFXPoint = CGPoint(x: midiWithFX.fxRect!.midX, y: midiWithFX.fxRect!.midY)
_ = grid.handlePointerEvent(event(.leftMouseDown, midiFXPoint))
_ = grid.handlePointerEvent(event(.leftMouseUp, midiFXPoint))
precondition(openedMIDIFX.count == 2 && openedMIDIFX[1].0 == midiWithFX.id && !openedMIDIFX[1].1, "MIDI item FX header opens the same item chain as its context menu")
print("MIDI_EXISTING_FX_HEADER_AND_CONTEXT_OPEN_OWN_ITEM_CHAIN_OK")

var glued = Set<UUID>()
menuGrid.glue = { glued = $0 }
menuGrid.updateSelection([contextMIDI, contextAudibleID, contextVideoID, contextTextID])
invoke(menuGrid.itemContextMenu(for: contextMIDI), "glueSelection")
precondition(glued == [contextMIDI, contextAudibleID], "Glue preserves selected audio and MIDI across tracks for atomic validation")
menuGrid.updateSelection([contextAudibleID])
invoke(menuGrid.itemContextMenu(for: contextAudibleID), "glueSelection")
precondition(glued == [contextAudibleID], "A single audio item can also be unified")
print("AUDIO_MIDI_GLUE_MENU_COMPLETE_SELECTION_AND_SINGLE_ITEM_OK")

// Item headers expose gain, M, FX and pan; values share the hover/drag bubble.
grid.removeFromSuperview(); window.contentView = grid
grid.frame = NSRect(x: 0, y: 0, width: 800, height: 600); grid.timelineOrigin = .zero
grid.headerHeight = 71; grid.interactionBlocked = false
NativeTimelineInputGate.shared.setBlocked(false, for: window)
grid.items = [GridSelectionItem(id: first, rect: CGRect(x: 100, y: 100, width: 240, height: 50))]
var panEdits: [(UUID, Double, Bool)] = []
grid.pan = { panEdits.append(($0,$1,$2)) }
let compactHeader = grid.items[0], panRect = grid.items[0].panKnobRect!
precondition(compactHeader.phaseRect == nil && compactHeader.gainLabelRect == nil && compactHeader.panLabelRect == nil,
             "phase and permanent readouts stay out of the item strip")
precondition(compactHeader.gainKnobRect!.maxX < compactHeader.muteRect!.minX && compactHeader.muteRect!.maxX < compactHeader.fxRect!.minX && compactHeader.fxRect!.maxX < panRect.minX,
             "header keeps gain, mute, FX and pan in order")
let beforeMixSeeks = seeks.count
_ = grid.handlePointerEvent(event(.leftMouseDown, CGPoint(x: panRect.midX, y: panRect.midY)))
_ = grid.handlePointerEvent(event(.leftMouseDragged, CGPoint(x: panRect.midX, y: panRect.midY - 60)))
_ = grid.handlePointerEvent(event(.leftMouseUp, CGPoint(x: panRect.midX, y: panRect.midY - 60)))
precondition(!panEdits.isEmpty && panEdits.last!.2 && seeks.count == beforeMixSeeks,
             "pan edits commit without seeking or dragging the item")
print("ITEM_COMPACT_CONTROLS_AND_PAN_GESTURE_OK")

// Locking starts at the native pointer boundary: no callback and no local
// needle preview may run before the controller rejects a value.
grid.itemMixLocks = TimelineItemControlLocks(volume: true, pan: true)
let lockedGainCount = gainMotions.count, lockedPanCount = panEdits.count
func headerBitmap(_ rect: CGRect) -> Data {
    let bitmap = grid.bitmapImageRepForCachingDisplay(in: rect)!
    grid.cacheDisplay(in: rect, to: bitmap)
    return Data(bytes: bitmap.bitmapData!, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
}
for knob in [compactHeader.gainKnobRect!, compactHeader.panKnobRect!] {
    let point = CGPoint(x: knob.midX, y: knob.midY)
    let before = headerBitmap(knob)
    _ = grid.handlePointerEvent(event(.leftMouseDown, point))
    _ = grid.handlePointerEvent(event(.leftMouseDragged, CGPoint(x: point.x, y: point.y - 60)))
    precondition(headerBitmap(knob) == before, "a locked knob must not move visually during drag")
    _ = grid.handlePointerEvent(event(.leftMouseUp, CGPoint(x: point.x, y: point.y - 60)))
    _ = grid.handlePointerEvent(event(.leftMouseDown, point, clicks: 2))
    _ = grid.handlePointerEvent(event(.leftMouseUp, point, clicks: 2))
}
precondition(gainMotions.count == lockedGainCount && panEdits.count == lockedPanCount,
    "locked gain and pan neither preview, commit nor reset")
grid.itemMixLocks = TimelineItemControlLocks()
print("ITEM_MIX_LOCK_BLOCKS_NATIVE_GESTURES_AND_NEEDLE_PREVIEWS_OK")

// Growing the title strip only consumes body space; track/item bounds and time
// coordinates remain identical, including the collapsed representation.
for height: CGFloat in [24, 27, 60, 180] {
    let bounds = CGRect(x: 10, y: 20, width: 400, height: height)
    let item = GridSelectionItem(id: UUID(), rect: bounds, duration: 12)
    precondition(item.rect == bounds)
    precondition(item.muteRect!.height == GridSelectionItem.headerHeight)
    precondition(item.fadeTop == bounds.minY + GridSelectionItem.bodyInset)
    for control in [item.muteRect, item.fxRect, item.phaseRect, item.panKnobRect, item.panLabelRect, item.gainKnobRect, item.gainLabelRect].compactMap({ $0 }) {
        precondition(control.maxY < item.fadeTop && bounds.contains(control))
    }
}
print("ITEM_ENLARGED_HEADER_PRESERVES_BOUNDS_AND_SEPARATES_CONTROLS_FROM_WAVEFORM_OK")

// A requested zoom may precede its native layout. Stable editing callbacks
// must continue seeking in the displayed scale until that layout commits.
let projectionWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
projectionWindow.isReleasedWhenClosed = false
let projectionView = GridSelectionView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
projectionWindow.contentView = projectionView
let projection = GridSelectionProjection()
var projectedSeeks: [CGFloat] = []
let inputTemplate = GridSelectionInput(origin: .zero, headerHeight: 20, items: [], selected: [],
    selectionChanged: { _ in }, mute: { _ in }, move: { _, _, _, _ in },
    seek: { x, _ in projectedSeeks.append(x / projection.pixelsPerSecond) }, createRegion: { _ in }, projection: projection)
inputTemplate.projected(pixelsPerSecond: 10, itemGuide: nil).apply(to: projectionView)
let pendingProjection = inputTemplate.projected(pixelsPerSecond: 20, itemGuide: nil)
func clickProjectedInput() {
    let location = projectionView.convert(CGPoint(x: 240, y: 100), to: nil)
    for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
        let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: projectionWindow.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        precondition(projectionView.handlePointerEvent(event))
    }
}
clickProjectedInput()
pendingProjection.apply(to: projectionView)
clickProjectedInput()
precondition(projectedSeeks == [24, 12], "seek uses committed geometry before and after zoom, without recreating the callback")
let projectionGuide = CGRect(x: 80, y: 0, width: 120, height: 0)
inputTemplate.applyProjection(to: projectionView, pixelsPerSecond: 40, itemGuide: projectionGuide)
clickProjectedInput()
precondition(projectedSeeks == [24, 12, 6], "direct native zoom updates the scale used by retained editing callbacks")
precondition(projectionView.itemGuide == projectionGuide, "native scale changes update the drag guide with the same projection")
inputTemplate.applyProjection(to: projectionView, pixelsPerSecond: 5, itemGuide: nil)
clickProjectedInput()
precondition(projectedSeeks == [24, 12, 6, 48] && projectionView.itemGuide == nil,
             "zoom reversals use the new scale and clear a completed drag guide")
projectionWindow.close()
print("STABLE_ITEM_ACTIONS_FOLLOW_COMMITTED_ZOOM_GEOMETRY_OK")

// A preview replaces the input's immutable layout between drag and release.
// The native gesture must keep its original anchor and the whole selection,
// even when one point represents hundreds of seconds at distant zoom.
MainActor.assumeIsolated {
for scale: CGFloat in [0.01, 0.05, 0.3, 1, 100] {
    let dragWindow = NSWindow(contentRect: CGRect(x: -5000, y: -5000, width: 600, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: false)
    dragWindow.isReleasedWhenClosed = false
    let dragView = GridSelectionView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
    dragWindow.contentView = dragView
    let firstID = UUID(), secondID = UUID()
    let movingIDs: Set<UUID> = [firstID, secondID]
    var selectedIDs = movingIDs
    let originalStart = 100 / scale
    var deliveries: [(start: CGFloat, ended: Bool, selection: Set<UUID>)] = []
    func input(previewStart: CGFloat) -> GridSelectionInput {
        let projection = GridSelectionProjection()
        let layout = GridSelectionLayout(items: [
            GridSelectionItem(id: firstID, rect: CGRect(x: previewStart, y: 140, width: 200 / scale, height: 80), duration: 200 / scale),
            GridSelectionItem(id: secondID, rect: CGRect(x: previewStart + 80 / scale, y: 240, width: 200 / scale, height: 80), duration: 200 / scale)
        ], timeCoordinates: true)
        return GridSelectionInput(origin: .zero, headerHeight: 20, items: [], selected: selectedIDs,
            selectionChanged: { selectedIDs = $0 }, mute: { _ in }, move: { id, translation, pointerY, ended in
                precondition(id == firstID && pointerY.isFinite)
                deliveries.append((originalStart + translation.width / projection.pixelsPerSecond, ended, selectedIDs))
            }, seek: { _, _ in preconditionFailure("A completed drag must not seek") }, createRegion: { _ in },
            indexedLayout: layout, pixelsPerSecond: scale, projection: projection)
    }
    func send(_ type: NSEvent.EventType, x: CGFloat) {
        let point = dragView.convert(CGPoint(x: x, y: 190), to: nil)
        let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: dragWindow.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        precondition(dragView.handlePointerEvent(event))
    }
    input(previewStart: originalStart).apply(to: dragView)
    send(.leftMouseDown, x: 160)
    send(.leftMouseDragged, x: 190)
    precondition(deliveries.count == 1 && !deliveries[0].ended)
    let displayed = deliveries[0].start
    input(previewStart: displayed).apply(to: dragView)
    send(.leftMouseUp, x: 190)
    precondition(deliveries.count == 2 && deliveries[1].ended)
    precondition(abs(deliveries[1].start - displayed) < 1e-8 && abs(displayed - (originalStart + 30 / scale)) < 1e-8,
                 "mouse-up must commit the displayed position, not a new preview-relative delta")
    precondition(deliveries.allSatisfy { $0.selection == movingIDs } && selectedIDs == movingIDs,
                 "preview and release keep every selected item in the move")
    dragWindow.close()
}
}
print("DISTANT_ZOOM_ITEM_PREVIEW_RELEASE_AND_MULTI_SELECTION_KEEP_ORIGINAL_DRAG_ANCHOR_OK")

// A native item press can consume the event before the passive panel monitor.
// Selecting its track must not retain the previous mixer/setlist keyboard focus.
MainActor.assumeIsolated {
let focusWindow = GridCursorWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
let focusRoot = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 400))
focusWindow.contentView = focusRoot
let focusGrid = GridSelectionView(frame: NSRect(x: 200, y: 0, width: 600, height: 400))
focusRoot.addSubview(focusGrid)
let focusItems = [GridSelectionItem(id: UUID(), rect: CGRect(x: 100, y: 100, width: 200, height: 80)),
                  GridSelectionItem(id: UUID(), rect: CGRect(x: 350, y: 100, width: 100, height: 80))]
var focusTrackSelected = false, focusGridAll = 0, focusTracksAll = 0, focusListAll = 0
let focusInput = GridSelectionInput(origin: .zero, headerHeight: 40, items: focusItems, selected: [],
    selectionChanged: { _ in }, mute: { _ in }, move: { _, _, _, _ in }, seek: { _, _ in }, createRegion: { _ in },
    selectRow: { _ in focusTrackSelected = true }, pointerDown: { EditorSelectionRouter.shared.handlePointer($0) })
focusInput.apply(to: focusGrid)
func focusArea(_ rect: CGRect, _ scope: EditorSelectionArea.Scope, _ action: @escaping () -> Bool) -> EditorSelectionAreaView {
    let area = EditorSelectionAreaView(frame: rect); area.scope = scope; area.selectAll = action
    focusRoot.addSubview(area); return area
}
let focusGridArea = focusArea(CGRect(x: 0, y: 0, width: 800, height: 400), .grid) {
    focusGridAll += 1; focusGrid.updateSelection(Set(focusItems.map(\.id))); return true
}
let focusTrackArea = focusArea(CGRect(x: 0, y: 0, width: 200, height: 400), .tracks) { focusTracksAll += 1; return true }
let focusListArea = focusArea(CGRect(x: 800, y: 0, width: 200, height: 400), .setlist) { focusListAll += 1; return true }
func focusClick(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
    NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: focusWindow.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
}
let focusKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
    windowNumber: focusWindow.windowNumber, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)!
let focusRouter = EditorSelectionRouter.shared
for previousX: CGFloat in [100, 900] {
    focusRouter.handlePointer(focusClick(.leftMouseDown, CGPoint(x: previousX, y: 200)))
    precondition(focusRouter.selectAll(focusKey))
    let itemPoint = focusGrid.convert(CGPoint(x: 180, y: 145), to: nil)
    // Deliberately do NOT deliver this consumed click to the passive router.
    precondition(focusGrid.handlePointerEvent(focusClick(.leftMouseDown, itemPoint)))
    precondition(focusGrid.handlePointerEvent(focusClick(.leftMouseUp, itemPoint)))
    precondition(focusTrackSelected && focusGrid.selected == [focusItems[0].id])
    precondition(focusRouter.selectAll(focusKey))
    precondition(focusGrid.selected == Set(focusItems.map(\.id)))
}
precondition(focusGridAll == 2 && focusTracksAll == 1 && focusListAll == 1)
// Explicitly clicking the mixer still restores track selection priority.
focusRouter.handlePointer(focusClick(.leftMouseDown, CGPoint(x: 100, y: 200)))
precondition(focusRouter.selectAll(focusKey) && focusTracksAll == 2 && focusGridAll == 2)
withExtendedLifetime([focusGridArea, focusTrackArea, focusListArea, focusWindow]) {}
print("CONSUMED_ITEM_CLICK_OWNS_SELECT_ALL_DESPITE_TRACK_SELECTION_OK")
}

// The interval follows visual row/time order, including offscreen items and
// repeated/reversed Shift clicks. Command remains an individual toggle.
MainActor.assumeIsolated {
    let rangeWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
    rangeWindow.isReleasedWhenClosed = false
    let rangeGrid = GridSelectionView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    rangeWindow.contentView = rangeGrid
    let rangeIDs = (0..<5).map { _ in UUID() }
    let rangeItems = rangeIDs.enumerated().map { index, id in
        GridSelectionItem(id: id, rect: CGRect(x: 20 + index * 140, y: 80, width: 110, height: 120), duration: 110)
    }
    let lowerItems = rangeItems.map { GridSelectionItem(id: UUID(), rect: $0.rect.offsetBy(dx: 0, dy: 150), duration: 110) }
    rangeGrid.items = (rangeItems + lowerItems).reversed()
    func rangeClick(_ index: Int, _ flags: NSEvent.ModifierFlags = [], lower: Bool = false) {
        let point = rangeGrid.convert(CGPoint(x: 75 + index * 140, y: lower ? 310 : 160), to: nil)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: rangeWindow.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            if type == .leftMouseDown { rangeGrid.mouseDown(with: event) } else { rangeGrid.mouseUp(with: event) }
        }
    }
    rangeClick(1)
    rangeClick(4, .shift)
    precondition(rangeGrid.selected == Set(rangeIDs[1...4]))
    rangeClick(1, .shift, lower: true)
    precondition(rangeGrid.selected == Set(rangeIDs[1...4]).union(lowerItems[1...4].map(\.id)),
                 "Shift-click on another track must extend every selected column")
    rangeClick(2, .shift)
    precondition(rangeGrid.selected == Set(rangeIDs[1...2]), "Shift retains its first anchor when narrowing")
    rangeClick(0, .shift)
    precondition(rangeGrid.selected == Set(rangeIDs[0...1]), "Shift selects in reverse")
    rangeClick(4, .command)
    precondition(rangeGrid.selected == Set([rangeIDs[0], rangeIDs[1], rangeIDs[4]]))
    rangeClick(1, .command)
    precondition(rangeGrid.selected == Set([rangeIDs[0], rangeIDs[4]]))
    rangeClick(3)
    precondition(rangeGrid.selected == [rangeIDs[3]])
    func shiftedEvent(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: rangeGrid.convert(point, to: nil), modifierFlags: .shift,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: rangeWindow.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    }
    var shiftMoves: [(UUID, Bool)] = [], shiftResizes: [(UUID, Bool, Bool)] = []
    rangeGrid.move = { id, _, _, ended in shiftMoves.append((id, ended)) }
    rangeGrid.resize = { id, left, _, ended in shiftResizes.append((id, left, ended)) }
    for x: CGFloat in [495, 441, 549] {
        let start = CGPoint(x: x, y: 160), end = CGPoint(x: x + 12.5, y: 160)
        precondition(rangeGrid.handlePointerEvent(shiftedEvent(.leftMouseDown, start)))
        precondition(rangeGrid.handlePointerEvent(shiftedEvent(.leftMouseDragged, end)))
        precondition(rangeGrid.handlePointerEvent(shiftedEvent(.leftMouseUp, end)))
    }
    precondition(shiftMoves.map { $0.1 } == [false, true] && shiftMoves.allSatisfy { $0.0 == rangeIDs[3] },
                 "Shift held before mouse-down permits item movement")
    precondition(shiftResizes.map { $0.1 } == [true, true, false, false] &&
                 shiftResizes.map { $0.2 } == [false, true, false, true],
                 "Shift held before mouse-down permits either resize edge")
    precondition(rangeGrid.selected == [rangeIDs[3]], "Shift drags do not become range selections")
    let cancelledPoint = CGPoint(x: 75, y: 160)
    _ = rangeGrid.handlePointerEvent(shiftedEvent(.leftMouseDown, cancelledPoint))
    NativeTimelineInputGate.shared.cancelPendingClicks(for: rangeWindow)
    _ = rangeGrid.handlePointerEvent(shiftedEvent(.leftMouseUp, cancelledPoint))
    precondition(rangeGrid.selected == [rangeIDs[3]], "Scrolling cancels a pending Shift selection")
    _ = rangeGrid.handlePointerEvent(shiftedEvent(.leftMouseDown, cancelledPoint))
    _ = rangeGrid.handlePointerEvent(shiftedEvent(.leftMouseUp, CGPoint(x: 810, y: 160)))
    precondition(rangeGrid.selected == [rangeIDs[3]], "Releasing outside cancels a pending Shift selection")
    rangeWindow.close()
    print("GRID_ITEM_SHIFT_INTERVAL_DRAG_RESIZE_CANCEL_AND_COMMAND_TOGGLE_OK")
}

// The shared edge owns a distinct cursor and one atomic drag callback.
do {
    let view = GridSelectionView(frame: NSRect(x: 0,y: 0,width: 400,height: 160))
    let host = NSWindow(contentRect: view.frame,styleMask: [.borderless],backing: .buffered,defer: false)
    host.contentView = view
    let left = UUID(), right = UUID()
    view.items = [GridSelectionItem(id: left,rect: CGRect(x: 20,y: 20,width: 160,height: 100),teleprompterText: true,duration: 10,trackIndex: 0),
                  GridSelectionItem(id: right,rect: CGRect(x: 180,y: 20,width: 160,height: 100),teleprompterText: true,duration: 10,trackIndex: 0)]
    precondition(view.sharedBoundary(at: CGPoint(x: 180,y: 75)) == nil, "Unselected text does not share a resize gesture")
    view.updateSelection([left])
    precondition(view.sharedBoundary(at: CGPoint(x: 180,y: 75)) == nil, "Both adjacent texts must be selected")
    view.updateSelection([left, right])
    precondition(view.sharedBoundary(at: CGPoint(x: 180,y: 75))?.left == left)
    precondition(view.pointerCursor(at: CGPoint(x: 180,y: 75)) !== NSCursor.resizeLeftRight)
    precondition(view.sharedBoundary(at: CGPoint(x: 180,y: 25)) == nil,"Keep header controls separate")
    var previews = 0, commits = 0, ordinary = 0
    view.resizeShared = { a,b,delta,ended in
        precondition(a == left && b == right && delta == 25)
        if ended { commits += 1 } else { previews += 1 }
    }
    view.resize = { _,_,_,_ in ordinary += 1 }
    for (type,x) in [(NSEvent.EventType.leftMouseDown,180.0),(.leftMouseDragged,205.0),(.leftMouseUp,205.0)] {
        let event=NSEvent.mouseEvent(with:type,location:view.convert(CGPoint(x:x,y:75),to:nil),modifierFlags:[],timestamp:0,windowNumber:host.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:1)!
        if type == .leftMouseDown { view.mouseDown(with:event) } else if type == .leftMouseDragged { view.mouseDragged(with:event) } else { view.mouseUp(with:event) }
    }
    precondition(previews == 1 && commits == 1 && ordinary == 0)
    var locked = view.items; locked[1].resizable = false; view.items = locked
    precondition(view.sharedBoundary(at:CGPoint(x:180,y:75)) == nil)
    locked[1].resizable = true; locked[1].laneIndex = 1; view.items = locked
    precondition(view.sharedBoundary(at:CGPoint(x:180,y:75)) == nil)
    locked[1].laneIndex = 0; locked[1].trackIndex = 1; view.items = locked
    precondition(view.sharedBoundary(at:CGPoint(x:180,y:75)) == nil, "Both items must belong to the same track")
    locked[1].trackIndex = 0; locked[1].teleprompterText = false; view.items = locked
    precondition(view.sharedBoundary(at:CGPoint(x:180,y:75))?.left == left)
    locked[0].teleprompterText = false; view.items = locked
    precondition(view.sharedBoundary(at:CGPoint(x:180,y:75))?.left == left, "Adjacent audio items share their boundary")
    print("SHARED_ITEM_BOUNDARY_DISTINCT_CURSOR_SINGLE_COMMIT_LOCK_AND_LANE_OK")
}


do {
    final class TimelineDocument: NSView { override var isFlipped: Bool { true } }
    let scroll = GridNativeScrollView(frame: CGRect(x: 0, y: 0, width: 600, height: 440))
    scroll.borderType = .noBorder
    scroll.documentView = TimelineDocument(frame: CGRect(x: 0, y: 0, width: 600, height: 1800))
    scroll.showTimelineVerticalBar(inset: 55)
    let bar = scroll.subviews.compactMap { $0 as? GridNativeScrollView.GreenScroller }.first!
    precondition(bar.frame.height == 385 && scroll.contentView.frame.maxX == bar.frame.minX,
        "The draggable bar uses a separate gutter below the ruler")
    scroll.contentView.scroll(to: CGPoint(x: 0, y: 340))
    scroll.reflectScrolledClipView(scroll.contentView)
    let range = CGFloat(1800) - scroll.contentView.bounds.height
    precondition(abs(bar.doubleValue - 340 / range) < 0.001, "Wheel and row navigation must move the thumb")
    bar.doubleValue = 0.8
    NSApp.sendAction(bar.action!, to: bar.target, from: bar)
    precondition(abs(scroll.contentView.bounds.minY - 0.8 * range) < 1,
        "The thumb must scroll the shared grid and Track Mixer clip")
    scroll.prepareTrackHeightAnchor(to: 550, height: 80)
    precondition(scroll.trackHeightAnchor(for: 64, documentHeight: 1800) == nil,
        "The previous row geometry cannot commit an anchor for a newer height")
    precondition(scroll.trackHeightAnchor(for: 80, documentHeight: 1800) == 550)
    scroll.commitTrackHeightAnchor()
    precondition(scroll.contentView.bounds.minY == 550 &&
        scroll.trackHeightAnchor(for: 80, documentHeight: 1800) == nil)
    print("TIMELINE_VERTICAL_BAR_GUTTER_SCROLL_SYNC_AND_HEIGHT_ANCHOR_OK")
}
