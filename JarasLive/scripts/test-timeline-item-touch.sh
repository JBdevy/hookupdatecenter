#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/jaras-touch-item.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
python3 - "$test_dir" <<'PY'
from pathlib import Path
import sys
out = Path(sys.argv[1])
grid = Path('Apple/Shared/GridSelectionInput.swift').read_text()
theme = Path('Apple/Shared/Theme.swift').read_text()
models = Path('Application/Project/ProjectModels.swift').read_text()
geometry = grid[:grid.index('/// Immutable item metadata')]
text = grid[grid.index('enum GridSelectionHeaderText {'):grid.index('enum GridSelectionHeaderControls {')]
typography = theme[theme.index('// App-owned typography.'):]
color = next(line for line in theme.splitlines() if 'init(hex: UInt32)' in line)
elastic = models[models.index('public struct ElasticPoint:'):models.index('public struct AudioClip:')]
limit = models.split('public static let maximumGainDecibels: Double = ', 1)[1].split(';', 1)[0]
(out/'metadata.swift').write_text('import AppKit\nimport CoreText\nimport SwiftUI\n'
    + 'extension Color {\n' + color + '\n}\n' + elastic + '\nenum AudioClip { static let maximumGainDecibels: Double = ' + limit + ' }\n'
    + geometry + '\n' + typography + '\n' + text)
(out/'main.swift').write_text('import AppKit\n' + Path('Tests/Apple/TimelineItemTouchGestureTests.swift').read_text())
PY
swiftc Application/Project/ItemFadeCurve.swift -O -swift-version 5 "$test_dir/metadata.swift" Apple/Shared/TimelineItemTouchGesture.swift "$test_dir/main.swift" -o "$test_dir/test"
"$test_dir/test"
