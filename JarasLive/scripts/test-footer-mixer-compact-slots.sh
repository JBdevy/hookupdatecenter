#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$(mktemp -d "${TMPDIR:-/tmp}/catlive-compact-mixer.XXXXXX")"
trap 'rm -rf "$build_dir"' EXIT
python3 - "$build_dir/main.swift" <<'PY'
from pathlib import Path
import sys
s = Path('Apple/Shared/TrackMixerRow.swift').read_text()
def declaration(start):
    first = s.index(start)
    return s[first:s.index('\n}', first) + 2]
controls = declaration('private struct FooterMixerResizableControls:')
geometry = declaration('private final class FooterMixerStripGeometryView:')
geometry = geometry.replace('footer.rootView = AnyView(FooterMixerResizableControls',
                            'FooterRootProbe.assignments += 1; footer.rootView = AnyView(FooterMixerResizableControls')
fader = Path('Apple/Shared/StemAudioPlayback.swift').read_text()
first = fader.index('enum MixerConsoleFaderGeometry {')
faderGeometry = fader[first:fader.index('\n}', first) + 2]
metrics = declaration('private enum FooterMixerMetrics {')
meterStyle = 'private enum MixerMeterStyle {\n' + next(line for line in fader.splitlines() if 'static let railThickness:' in line) + '\n}'

layout = declaration('private struct FooterMixerStripLayout {')
sections = declaration('private struct FooterSlotSectionsLayout {')
submenu = declaration('@MainActor private final class FooterPluginSubmenu:')
fixture = Path('Tests/Apple/FooterMixerCompactSlotsTests.swift').read_text()
Path(sys.argv[1]).write_text(fixture.replace('// PRODUCTION_CHANNEL_GEOMETRY', '\n'.join([meterStyle, faderGeometry, metrics, layout, sections, controls, geometry, submenu])))
PY
swiftc Apple/Shared/NativeTooltips.swift Apple/Shared/NativeTimelineInputGate.swift "$build_dir/main.swift" -o "$build_dir/test"
"$build_dir/test"
