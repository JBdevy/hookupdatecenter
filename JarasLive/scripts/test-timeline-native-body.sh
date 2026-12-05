#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -e /tmp/catlive-perf-measurement.lock ]]; then
  echo "Performance measurement is active; native body compilation deferred." >&2
  exit 2
fi
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/jaras-native-body.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
python3 - "$test_dir" <<'PY'
from pathlib import Path
import sys, os
out = Path(sys.argv[1])
source = Path('Apple/Shared/TimelineGridView.swift').read_text()
source = source.replace('    func update(_ items: [Item]) {',
    '    var nativeBodyInkUpdatesForTest = 0\n    var nativeBodyInkInvalidationsForTest = 0\n    func update(_ items: [Item]) {\n        nativeBodyInkUpdatesForTest += 1', 1)
source = source.replace('if hadItems || !items.isEmpty { needsDisplay = true }',
    'if hadItems || !items.isEmpty { nativeBodyInkInvalidationsForTest += 1; needsDisplay = true }', 1)
def declaration(needle):
    first = source.index(needle)
    return source[first:source.index('\n}', first) + 2]

def between(start, end):
    first = source.index(start)
    return source[first:source.index(end, first)]
parts = [declaration('enum TimelineTrackHeightLimits {'),
         between('@MainActor private struct NativeTimelineAudioBodyConfiguration', '/// Structural data changes'),
         between('private final class TimelineRenderMetadata {', '/// During a gain or fade gesture'),
         declaration('struct TimelineRenderKey:'),
         declaration('@MainActor private final class TimelineSelectionLayoutCache'),
         declaration('@MainActor private final class TrackLayoutCache'),
         declaration('@MainActor private final class RegionOverlapCache'),
         between('@MainActor private struct TrackRowLayout {', 'private struct TimelineHeader:'),
         declaration('private struct TimelineHostedItemCoverage:'),
         declaration('private enum TimelineCanvasCoverage {')]
stubs = '''import SwiftUI
import AppKit
import Combine
import AVFoundation
import UniformTypeIdentifiers
import Metal
private final class RecordingLaneLayout {
    static let shared = RecordingLaneLayout()
    struct Item { var track: UUID }
    var items: [UUID: Item] = [:]
    func count(for id: UUID, existing: Int) -> Int { existing }
}
'''
probes = '''
extension NativeTimelineItemBodyInkView {
    var nativeBodyInkItemsForTest: [Item] { items }
}
extension NativeTimelineAudioBodyView {
    var waveformIDsForTest: Set<UUID> { Set(visibleWaveforms.map { $0.clip.id }) }
    var inkForTest: [NativeTimelineItemBodyInkView.Item] { bodyInk.nativeBodyInkItemsForTest }
    var inkUpdatesForTest: Int { bodyInk.nativeBodyInkUpdatesForTest }
    var inkInvalidationsForTest: Int { bodyInk.nativeBodyInkInvalidationsForTest }
    var inkValuesForTest: [String] {
        inkForTest.map { item in
            switch item.content {
            case .text(let text, _), .label(let text), .movie(let text): return text.string
            case .emptyWaveform(let channels): return "channels:\(channels)"
            }
        }
    }
    var fillsForTest: MetalWaveformFrame? { fills.nativeBodyFrameForTest }
    var waveformsForTest: MetalWaveformFrame? { waveforms.nativeBodyFrameForTest }
    var fillSubmissionsForTest: Int { fills.nativeBodySubmissionsForTest }
    var waveformSubmissionsForTest: Int { waveforms.nativeBodySubmissionsForTest }
    var observesReadinessForTest: Bool { readiness != nil }
    func submitDeferredReadinessForTest() { submitWaveforms() }
    var surfaceGeometryForTest: [CGRect] {
        [frame, bounds, fills.frame, fills.bounds, waveforms.frame, waveforms.bounds, bodyInk.frame, bodyInk.bounds,
         fills.presentedContentFrame, waveforms.presentedContentFrame]
    }
}
'''
preflight = between('    @discardableResult private func prepareHostedViewport(', '    @discardableResult private func updateHostedItems')
preflight = preflight.replace('private func prepareHostedViewport', 'func prepareHostedViewport')
preflightTests = Path('Tests/Apple/TimelineNativeBodyPreflightTests.swift').read_text().replace('__NATIVE_BODY_PREFLIGHT_METHOD__', preflight)
text_colors = Path('Apple/Shared/TextItemEditor.swift').read_text()
text_colors = text_colors[text_colors.index('extension ItemTextColors {'):]
tests = Path('Tests/Apple/TimelineNativeBodyTests.swift').read_text() + '\n' + Path('Tests/Apple/TimelineMovieBodyTests.swift').read_text() + '\n' + preflightTests
if os.environ.get('CATLIVE_ZOOM_BENCHMARK') == '1':
    tests = Path('Tests/Apple/TimelineZoomBodyPerformanceTests.swift').read_text()
out.joinpath('main.swift').write_text(stubs + text_colors + '\n'.join(parts) + probes + tests)
renderer = Path('Apple/Shared/MetalWaveformRenderer.swift').read_text()
submit = '    func submit(_ frame: MetalWaveformFrame) {'
assert renderer.count(submit) == 1, 'The waveform surface submit method changed'
renderer = renderer.replace(submit, '''    private(set) var nativeBodySubmissionsForTest = 0
    private(set) var nativeBodyFrameForTest: MetalWaveformFrame?
    func submit(_ frame: MetalWaveformFrame) {
        nativeBodySubmissionsForTest += 1
        nativeBodyFrameForTest = frame''', 1)
out.joinpath('MetalWaveformRenderer.swift').write_text(renderer)
cache = Path('Apple/Shared/TimelineAudioWaveform.swift').read_text()
cache += '''
extension TimelineAudioWaveform {
    func pauseNativeBodyTestDecoding() { worker.suspend() }
    func resumeNativeBodyTestDecoding() { worker.resume() }
    func publishNativeBodyTestReadiness() { revision &+= 1 }
    func constrainNativeBodyTestCaches(_ constrained: Bool) {
        sources.totalCostLimit = constrained ? 1 : 48 * 1024 * 1024
        vertexBlocks.totalCostLimit = constrained ? 1 : 64 * 1024 * 1024
        vertexOverviews.totalCostLimit = constrained ? 1 : 32 * 1024 * 1024
    }
}
'''
out.joinpath('TimelineAudioWaveform.swift').write_text(cache)
selection = Path('Apple/Shared/GridSelectionInput.swift').read_text()
start = selection.index('struct ElasticOverlayGeometry {')
metrics = '\nimport AppKit\nimport CoreText\n'+selection[selection.index('enum GridSelectionHeaderText {'):selection.index('enum GridSelectionHeaderControls {')]
appearance = selection.index('enum TrackMixerButtonAppearance {')
appearance = selection[appearance:selection.index('\n}', appearance) + 2]
out.joinpath('GridSelectionGeometry.swift').write_text('import SwiftUI\n' + appearance + '\n' + selection[start:selection.index('#if os(macOS)\nimport AppKit', start)] + metrics)
PY
swiftc Application/Project/LinkedStemMedia.swift -O -swift-version 5 -target "$(uname -m)-apple-macos12.0" \
  Apple/Shared/TimelineRenderDiagnostics.swift Apple/Shared/TimelineVisibleClipIndex.swift Application/Project/TimelinePointerSelection.swift \
  Application/Project/OutputPatch.swift Application/Project/DrummerPadKit.swift Application/Project/NativeFXSettings.swift \
  Application/Project/TrackRouting.swift Application/Project/MultiLoop.swift \
  Application/Project/TrackAutomation.swift Application/Controls/NativeFXParameter.swift Application/Project/ProjectModels.swift Application/Project/MIDIItem.swift Application/Project/ItemFade.swift Application/Project/ItemFadeCurve.swift Application/Project/TimelineTempo.swift \
  Application/Project/ClipRepetition.swift Application/Project/AudioFileRead.swift Application/Project/ProjectDocumentCodec.swift Tests/Apple/VideoWaveformFixtures.swift \
  Apple/Shared/Theme.swift Apple/Shared/NativeTooltips.swift Apple/Shared/NativeTimelineInputGate.swift \
  Apple/Shared/TimelineItemWaveformColors.swift Apple/Shared/ItemWaveformPreview.swift "$test_dir/TimelineAudioWaveform.swift" \
  "$test_dir/MetalWaveformRenderer.swift" Apple/Shared/TimelineMetalWaveforms.swift \
  "$test_dir/GridSelectionGeometry.swift" "$test_dir/main.swift" -o "$test_dir/test"
if [[ "${CATLIVE_ZOOM_PROFILE:-0}" == "1" ]]; then
  "$test_dir/test" &
  benchmark_pid=$!
  sample "$benchmark_pid" 12 -file /tmp/catlive-zoom-body-sample.txt >/dev/null 2>&1
  wait "$benchmark_pid"
else
  "$test_dir/test"
fi
