#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "${TMPDIR:-/tmp}/catlive-gain-overlap.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
python3 - "$scratch/main.swift" <<'PYTHON'
from pathlib import Path
import sys
source = Path('Apple/Shared/GridSelectionInput.swift').read_text()
geometry = source[source.index('struct ElasticOverlayGeometry {'):source.index('struct TimelineItemControlLocks:')]
header = source[source.index('enum GridSelectionHeaderText {'):source.index('enum GridSelectionHeaderControls {')]
models = Path('Application/Project/ProjectModels.swift').read_text()
elastic = models[models.index('public struct ElasticPoint:'):models.index('public struct AudioClip:')]
theme = Path('Apple/Shared/Theme.swift').read_text()
typography = '// App-owned typography.' + theme.split('// App-owned typography.',1)[1]
buttons = source[source.index('enum TrackMixerButtonAppearance {'):source.index('#if CATLIVE_RENDER_DIAGNOSTICS')]
colors = 'extension Color {' + theme.split('extension Color {',1)[1].split('\n}',1)[0] + '\n}\n'
gain = models.split('public struct AudioClip:',1)[1].split('public var id:',1)[0].split('{',1)[1]
Path(sys.argv[1]).write_text('import AppKit\nimport SwiftUI\nimport CoreText\n' + colors + buttons + typography + elastic + 'enum AudioClip {' + gain + '}\n' + header + geometry + Path('Tests/Apple/GridGainOverlapTests.swift').read_text())
PYTHON
swiftc -swift-version 5 Application/Project/ItemFadeCurve.swift "$scratch/main.swift" -o "$scratch/test"
"$scratch/test"
