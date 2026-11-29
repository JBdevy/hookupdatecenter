#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/catlive-eq-graph.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
python3 - "$test_dir/main.swift" <<'PY'
from pathlib import Path
import sys

editor = Path('Apple/Shared/FXEditor.swift').read_text()
start = editor.index('private struct EQGraphInput:')
end = editor.index('#endif', start)
model = Path('Application/Project/NativeFXSettings.swift').read_text()
band_end = model.index('\n}', model.index('public struct EQBand:')) + 2
fixture = Path('Tests/Apple/EQGraphInputTests.swift').read_text()
Path(sys.argv[1]).write_text('import SwiftUI\nimport AppKit\n' + model[:band_end] + '\n' + editor[start:end] + fixture)
PY
swiftc -swift-version 5 "$test_dir/main.swift" -o "$test_dir/test"
"$test_dir/test"
