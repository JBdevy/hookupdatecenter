import SwiftUI
import AppKit

private typealias FooterMixerStripContentKey = Int
private final class FooterMixerHostingView: NSHostingView<AnyView> {
    func registerChannelGeometry(_ view: FooterMixerStripGeometryView) {}
}
private struct NativeLibraryTrackDrop {
    static let type = NSPasteboard.PasteboardType("fixture")
    static let types = [type]
    func operation(for sender: NSDraggingInfo, in view: NSView) -> NSDragOperation { [] }
    func perform(_ sender: NSDraggingInfo, in view: NSView) -> Bool { false }
}
private extension View {
    func workspaceControlsAppearActive() -> some View { self }
}

private enum FooterRootProbe { static var assignments = 0 }

// PRODUCTION_CHANNEL_GEOMETRY

for height: CGFloat in [410, 500] {
    let focused = FooterMixerStripLayout(height: height, iconHeight: 40)
    let horizontal = FooterMixerStripLayout(height: height, iconHeight: 40, expandsRails: true)
    precondition(horizontal.controlsHeight > focused.controlsHeight)
    let slots = FooterSlotSectionsLayout(height: horizontal.slotsHeight, hasRouting: true,
                                        secondRow: true, separatedRouting: true)
    precondition(slots.pluginsHeight >= 19 && slots.outputsHeight >= 19)
    precondition(slots.dividerHeight >= FooterSlotSectionsLayout.bypassRowHeight + FooterSlotSectionsLayout.secondRowHeight,
                 "Longer rails must leave Copy/Paste visible")
}

let standardRoutingHeight: CGFloat = 70
private let expandedSlots = FooterSlotSectionsLayout(height: 300, hasRouting: true, secondRow: true,
                                            separatedRouting: true, routingContentHeight: standardRoutingHeight)
precondition(expandedSlots.outputsHeight == standardRoutingHeight + 8)
let expandedEffectSlots = FooterSlotSectionsLayout.effectSlotCount(height: expandedSlots.pluginsHeight, focused: false)
precondition(expandedEffectSlots > 6)
precondition(expandedSlots.pluginsHeight - CGFloat(expandedEffectSlots * 21 - 2) < 21)
precondition(FooterSlotSectionsLayout.effectSlotCount(height: 50, focused: false) == 6)
precondition(FooterSlotSectionsLayout.effectSlotCount(height: 400, focused: true) == 3)
precondition(expandedSlots.pluginsHeight + expandedSlots.dividerHeight + expandedSlots.outputsHeight == 300)

// The native scroll view consumes 16 points and the strip wrapper 5 points at the top.
private let retainedStrip = FooterMixerStripLayout(height: FooterMixerMetrics.unclippedHeight - FooterMixerMetrics.toolbarHeight - 16 - FooterMixerStripLayout.outerInset,
                                          iconHeight: 40, expandsRails: true)
private let firstOpen = FooterSlotSectionsLayout(height: retainedStrip.slotsHeight, hasRouting: true, secondRow: true,
                                        separatedRouting: true, routingContentHeight: standardRoutingHeight)
precondition(firstOpen.outputsHeight == standardRoutingHeight + 8,
             "Minimum dock height must retain the entire standard routing block before clipping")
precondition(firstOpen.pluginsHeight >= 6 * 21 - 2,
             "The retained layout must fit six FX slots even on first open")

private struct Slot: NSViewRepresentable {
    let tag: Int
    func makeNSView(context: Context) -> NSButton { NSButton() }
    func updateNSView(_ button: NSButton, context: Context) { button.tag = tag }
}
@MainActor private func button(_ root: NSView) -> NSButton? {
    if let hit = root as? NSButton { return hit }
    return root.subviews.lazy.compactMap(button).first
}
MainActor.assumeIsolated {
    _ = NSApplication.shared
    let rect = NSRect(x: -20000, y: -20000, width: 85, height: 724)
    let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let geometry = FooterMixerStripGeometryView()
    geometry.setViewportHeight(230)
    func update(_ value: Int) {
        geometry.update(iconHeight: 0, slots: AnyView(Slot(tag: value)), contentKey: value) { _ in AnyView(Color.gray) }
    }
    func settle() {
        for _ in 0..<3 { geometry.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.015)) }
    }
    update(1)
    window.contentView = geometry
    window.orderBack(nil)
    defer { window.orderOut(nil) }
    settle()
    precondition(geometry.subviews.count == 1, "The zero-height FX/Sends region must not create a hosting tree")
    update(2)
    geometry.setViewportHeight(360); settle()
    let slots = geometry.subviews.first { button($0)?.tag == 2 }
    precondition(slots != nil && slots?.isHidden == false, "Expanding a channel must install its latest controls immediately")
    geometry.setViewportHeight(230); settle()
    precondition(slots?.isHidden == true)
    update(3)
    geometry.setViewportHeight(380); settle()
    precondition(geometry.subviews.count == 2 && slots.map { button($0)?.tag == 3 } == true,
                 "A hidden channel must reuse its existing host with updated controls when expanded")
    print("COMPACT_HOZ_CHANNEL_SKIPS_HIDDEN_FX_HOST_AND_RETAINS_EXPANDED_CONTROLS_OK")

    geometry.update(iconHeight: 0, slots: AnyView(Slot(tag: 3)), contentKey: 3, expandsRails: true) {
        AnyView(Color.gray.frame(height: $0))
    }
    settle()
    let assignments = FooterRootProbe.assignments
    for height in Array(215...430) + Array((215...430).reversed()) {
        geometry.setViewportHeight(CGFloat(height))
        geometry.layoutSubtreeIfNeeded()
    }
    settle()
    precondition(FooterRootProbe.assignments == assignments, "Dragging across rail thresholds must retain the control root")
    print("HOZ_CHANNEL_RESIZE_RETAINS_CONTROL_ROOT_IN_BOTH_DIRECTIONS_OK")

    var chosen: [String] = []
    let submenu = NSMenu(title: "Reverb")
    let source = FooterPluginSubmenu(entries: [("native:Reverb", "Reverb"), ("vst3:123", "Reverb")]) {
        chosen.append($0)
    }
    submenu.delegate = source
    precondition(submenu.numberOfItems == 0)
    source.menuNeedsUpdate(submenu)
    source.menuNeedsUpdate(submenu)
    precondition(submenu.numberOfItems == 2)
    for item in submenu.items {
        precondition(NSApp.sendAction(item.action!, to: item.target, from: item))
    }
    precondition(chosen == ["native:Reverb", "vst3:123"])
    print("HOZ_FX_SUBMENU_PRESERVES_ORDER_AND_DISTINCT_PLUGIN_IDENTITIES_OK")
}
