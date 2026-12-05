#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/catlive-footer-selection.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
python3 - "$test_dir/main.swift" <<'PY'
from pathlib import Path
import sys
source=Path('Apple/Shared/TrackMixerRow.swift').read_text()
start=source.index('private struct FooterRoutingChannel:')
components=source.index('private enum HozMixerComponent:')
bits=source[components:source.index('    var title:', components)] + '}\n'
state=bits + source[start:source.index('@MainActor extension ShowController', start)]
versions=source[source.index('private final class FooterMixerStripVersions'):source.index('private struct FooterMixerContent:')]
tests=Path('Tests/Apple/FooterMixerSelectionVersionsTests.swift').read_text()
Path(sys.argv[1]).write_text(tests.replace('// INSERT_RENDER_STATE',state).replace('// INSERT_STRIP_VERSIONS',versions))
PY
swiftc "$test_dir/main.swift" -o "$test_dir/test"
"$test_dir/test"
