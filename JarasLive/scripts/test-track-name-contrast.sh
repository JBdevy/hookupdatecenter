#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/jaras-track-name-contrast.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
python3 - "$test_dir/main.swift" <<'PY'
from pathlib import Path
import sys
theme = Path('Apple/Shared/Theme.swift').read_text()
start = theme.index('enum TrackNameContrast {')
helper = theme[start:theme.index('\nextension Color', start)]
drawingStart = theme.index('@MainActor final class NativeScreenDrawing {')
drawing = theme[drawingStart:theme.index('\n}', drawingStart) + 2]
row = Path('Apple/Shared/TrackMixerRow.swift').read_text()
start = row.index('private struct TrackDragTitle:')
native_title = row[start:row.index('\n#endif', start)]
stubs = '''import AppKit
import SwiftUI
@MainActor final class NativeDragEdgeScroll { func begin(from: NSView) {}; func stop() {} }
extension NSFont { static func jarasSystemFont(ofSize size: CGFloat, weight: NSFont.Weight) -> NSFont { systemFont(ofSize: size, weight: weight) } }
final class TrackReorderState: NSObject {
 var source: NSObject?
 func begin(track: UUID) {}
 func finish() {}
}
final class TrackSelectionRouter {
 static let shared = TrackSelectionRouter()
 fileprivate weak var editingTitle: TrackDragTitleView?
 fileprivate func addTitle(_ title: TrackDragTitleView) {}
 fileprivate func moveRename(from title: TrackDragTitleView, direction: Int) {}
 func handle(_ event: NSEvent) {} ; func perform(track: UUID, event: NSEvent, _ action: () -> Void) { action() }
}
'''
Path(sys.argv[1]).write_text(stubs + helper + '\n' + drawing + '\n' + native_title + '\n' + Path('Tests/Apple/TrackNameContrastTests.swift').read_text())
PY
swiftc -O -swift-version 5 Apple/Shared/NativeTimelineInputGate.swift "$test_dir/main.swift" -o "$test_dir/test"
"$test_dir/test"
