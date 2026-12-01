#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/catlive-env-input.XXXXXX")
trap 'rm -rf "$build_dir"' EXIT
python3 - "$build_dir" <<'PY'
from pathlib import Path
import sys
source = Path('Apple/Shared/AutomationEditor.swift').read_text()
start = source.index('@MainActor final class AutomationLaneView:')
source = source[start:source.index('#endif', start)]
directory = Path(sys.argv[1])
grid = Path('Apple/Shared/TimelineGridView.swift').read_text()
snap = grid[grid.index('enum TimelineSnapPreference {'):grid.index('struct TimelineMagnetIcon:')]
(directory/'view.swift').write_text('import AppKit\nimport SwiftUI\n' + snap + source)
(directory/'main.swift').write_text(Path('Tests/Apple/AutomationLaneInputTests.swift').read_text())
PY
swiftc -swift-version 5 Application/Project/OutputPatch.swift Application/Project/DrummerPadKit.swift Application/Project/NativeFXSettings.swift Application/Project/TrackRouting.swift Application/Project/MultiLoop.swift Application/Project/TrackAutomation.swift Application/Controls/NativeFXParameter.swift Application/Project/ProjectModels.swift Application/Project/MIDIItem.swift Application/Project/ItemFade.swift Application/Project/ItemFadeCurve.swift Application/Project/TimelineTempo.swift Apple/Shared/Theme.swift Apple/Shared/NativeTooltips.swift Apple/Shared/NativeTimelineInputGate.swift "$build_dir/view.swift" "$build_dir/main.swift" -o "$build_dir/test"
"$build_dir/test"
