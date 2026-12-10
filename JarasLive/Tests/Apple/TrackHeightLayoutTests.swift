MainActor.assumeIsolated {
    var tracks = [Track(heightScale: 0.5), Track(clips: [AudioClip(startTime: 0, duration: 5), AudioClip(startTime: 1, duration: 2)]), Track(heightScale: 1.5)]
    let cache = TrackLayoutCache(), key = TimelineRenderKey(revision: 1)
    let initial = cache.layout(tracks, height: 64, key: key)
    precondition(initial.lanes.map(\.count) == [1, 2, 1])
    precondition(zip(initial.heights, [34.0, 95.2, 102]).allSatisfy { abs($0 - $1) < 1e-9 })
    precondition(zip(initial.offsets, [0.0, 34, 129.2]).allSatisfy { abs($0 - $1) < 1e-9 })
    precondition(initial.globalLimits == 68...160)
    precondition(initial.uniformLimits == 34...240, "global controls must be usable even when an individual track reaches its limit")
    for frame in 0..<50 {
        let rows = cache.layout(tracks, height: CGFloat(24 + frame * 6), key: key)
        precondition(rows.lanes == initial.lanes && LaneBuildCounter.count == 3, "zoom shares expensive lane maps")
        precondition(abs(rows.heights[0] / rows.heights[2] - 1.0 / 3) < 1e-12)
        precondition(abs(rows.heights[1] / rows.heights[2] - 89.6 / 96) < 1e-12)
        precondition(rows.laneHeights.enumerated().allSatisfy { index, height in
            let limits = TrackHeightGeometry.laneLimits(count: rows.lanes[index].count, desktop: true)
            return limits.contains(Double(height))
        })
    }
    tracks[1].heightScale = 1.5
    let resized = cache.layout(tracks, height: 64, key: key)
    precondition(zip(resized.heights, [34.0, 142.8, 102]).allSatisfy { abs($0 - $1) < 1e-9 })
    precondition(zip(resized.offsets, [0.0, 34, 176.8]).allSatisfy { abs($0 - $1) < 1e-9 })
    precondition(LaneBuildCounter.count == 3 && resized.lanes == initial.lanes, "individual preview does not rebuild lanes")
    let uniformCache = TrackLayoutCache()
    let pair = [Track(), Track()]
    let uniform = uniformCache.layout(pair, height: 80, key: key)
    let individual = uniformCache.layout(pair, height: 80, key: key, preview: [pair[0].id: 1.5])
    precondition(uniform.heights == [80, 80] && individual.heights == [120, 80])
    precondition(pair[0].heightScale == nil && individual.lanes == uniform.lanes)
    precondition(uniformCache.layout(pair, height: 96, key: key).heights == [96, 96])
    tracks = [Track(heightScale: 1), Track(heightScale: 240.0 / 34)]
    let extreme = cache.layout(tracks, height: 64, key: TimelineRenderKey(revision: 2))
    precondition(extreme.heights[0] == 34 && abs(extreme.heights[1] - 240) < 1e-9 && extreme.globalLimits == 34...34)
    for height: CGFloat in [24, 48, 120, 240] {
        let rows = cache.layout(tracks, height: height, key: TimelineRenderKey(revision: 2))
        precondition(rows.heights[0] == 34 && abs(rows.heights[1] - 240) < 1e-9 && rows.baseHeight == 34, "a full-range pair stops shared zoom without changing ratios")
    }
    let takeCache = TrackLayoutCache()
    var session = (0..<200).map { _ in Track(clips: [AudioClip(startTime: 0, duration: 1)]) }
    _ = takeCache.layout(session, height: 64, key: TimelineRenderKey(revision: 1))
    let previousBuilds = LaneBuildCounter.count
    let take = AudioClip(startTime: 0, duration: 1, recordingLane: 1)
    let destination = session[87].id
    RecordingLaneLayout.shared.counts[destination] = 2
    RecordingLaneLayout.shared.items[take.id] = .init(track: destination, clip: take)
    let recordingRows = takeCache.layout(session, height: 64, key: TimelineRenderKey(revision: 1, recordingRevision: 1))
    precondition(recordingRows.lanes[87].count == 2 && LaneBuildCounter.count == previousBuilds + 1)
    session[87].clips.append(take)
    RecordingLaneLayout.shared.items[take.id] = nil
    RecordingLaneLayout.shared.counts[destination] = nil
    let committed = takeCache.layout(session, height: 64, key: TimelineRenderKey(revision: 2, recordingRevision: 2))
    precondition(committed.lanes[87].count == 2 && LaneBuildCounter.count == previousBuilds + 2)
    print("REC_TAKE_RESERVE_AND_COMMIT_REUSE_199_UNCHANGED_LANE_MAPS_OK")
    var recording = Track()
    RecordingLaneLayout.shared.counts[recording.id] = 3
    RecordingLaneLayout.shared.items[UUID()] = .init(track: recording.id, clip: AudioClip(startTime: 0, duration: 1))
    recording.heightScale = 1.5
    let activeTake = TrackRowLayout(tracks: [recording], baseHeight: 80)
    precondition(activeTake.lanes[0].count == 3 && abs(activeTake.laneHeights[0] - 84) < 1e-9)
    precondition(abs(activeTake.heights[0] - 252) < 1e-9, "active recording lanes use the same effective height")
    let remoteFirst = DAWRemoteState.Track(id: UUID(), name: "Short", color: 0x828282, volume: 1, pan: 0, mute: false, solo: false, clips: [], heightScale: 0.5)
    let remoteSecond = DAWRemoteState.Track(id: UUID(), name: "Tall", color: 0x828282, volume: 1, pan: 0, mute: false, solo: false, clips: [], laneCount: 2, heightScale: 1.5)
    precondition(DAWRemoteItemLayout.laneHeight(remoteFirst) == 43)
    precondition(DAWRemoteItemLayout.laneHeight(remoteFirst, scale: 0.1) == 24, "Remote retains its touch-specific minimum")
    precondition(DAWRemoteItemLayout.laneHeight(remoteSecond, scale: 0.1) == 26, "Remote retains its existing multi-lane minimum")
    precondition(abs(DAWRemoteItemLayout.rowHeight(remoteSecond) - 180.6) < 1e-9)
    let nativeMinimum = TrackHeightGeometry.minimumLaneHeight
    precondition(DAWRemoteItemLayout.rowHeight(remoteFirst, scale: 0.1, minimum: nativeMinimum) == nativeMinimum)
    precondition(DAWRemoteItemLayout.rowHeight(remoteSecond, scale: 0.1, minimum: nativeMinimum) == nativeMinimum)
    var resizedRemote = remoteSecond
    resizedRemote.heightScale = DAWRemoteItemLayout.resizedTrackHeightScale(remoteSecond, scale: 1,
        minimum: nativeMinimum, translation: 24)
    precondition(abs(DAWRemoteItemLayout.rowHeight(resizedRemote, minimum: nativeMinimum) - 204.6) < 1e-9,
        "Dragging a multilane row changes only its height by the pointer distance")
    resizedRemote.heightScale = DAWRemoteItemLayout.resizedTrackHeightScale(remoteSecond, scale: 1,
        minimum: nativeMinimum, translation: -400)
    precondition(DAWRemoteItemLayout.rowHeight(resizedRemote, minimum: nativeMinimum) == nativeMinimum)
    precondition(DAWRemoteItemLayout.resizedTrackHeightScale(resizedRemote, scale: 1,
        minimum: nativeMinimum, translation: -24) == nil, "Dragging against a floor must not edit the project")
    var tallest = remoteFirst
    tallest.heightScale = 1
    tallest.heightScale = DAWRemoteItemLayout.resizedTrackHeightScale(tallest, scale: 1,
        minimum: nativeMinimum, translation: 1000)
    precondition(DAWRemoteItemLayout.rowHeight(tallest, minimum: nativeMinimum) == 240, "A drag stops at the tallest lane")
    for shared in [1.5, 2.0, 2.5, 3.0] {
        precondition(DAWRemoteItemLayout.rowHeight(tallest, scale: shared, minimum: nativeMinimum)
            == max(240, DAWRemoteItemLayout.defaultLaneHeight * shared),
            "A taller shared height on reopening must not carry the tallest track past the limit")
    }
    var desktopScaled = tallest
    desktopScaled.heightScale = TrackHeightGeometry.maximumScale
    precondition(DAWRemoteItemLayout.rowHeight(desktopScaled, minimum: nativeMinimum) == 240,
        "The largest stored scale stays within the tallest lane")
    desktopScaled.laneCount = 2
    precondition(DAWRemoteItemLayout.rowHeight(desktopScaled, minimum: nativeMinimum) == 336,
        "Each of several lanes stops at its own limit")
    desktopScaled.laneCount = 1
    precondition(DAWRemoteItemLayout.resizedTrackHeightScale(desktopScaled, scale: 1,
        minimum: nativeMinimum, translation: 24) == nil, "Growing a row at the limit must not edit the project")
    desktopScaled.heightScale = DAWRemoteItemLayout.resizedTrackHeightScale(desktopScaled, scale: 1,
        minimum: nativeMinimum, translation: -40)
    precondition(abs(DAWRemoteItemLayout.rowHeight(desktopScaled, minimum: nativeMinimum) - 200) < 1e-9,
        "Shrinking starts from the height on screen")
    let region = DAWRemoteState.Region(id: UUID(), name: "Region", start: 0, end: 10, color: 0)
    let compact = DAWRemoteItemLayout.tracks([remoteSecond], within: region)[0]
    precondition(compact.heightScale == 1.5 && compact.laneCount == 1)
    let data = try! JSONEncoder().encode(remoteSecond)
    precondition(try! JSONDecoder().decode(DAWRemoteState.Track.self, from: data).heightScale == 1.5)

    for envelopeCount in 0...4 {
        let track = Track(automation: TrackAutomation(envelopes: Array(repeating: .init(), count: envelopeCount)))
        let layout = TrackRowLayout(tracks: [track], baseHeight: 96)
        let (audio, envelope) = retainedMixerHeights(layout, index: 0, slotHeight: layout.heights[0])
        precondition(audio == layout.audioHeights[0] && envelope == (envelopeCount == 0 ? 0 : layout.envelopeHeights[0]),
                     "Visible controls occupy the full audio row regardless of envelope count")
        for retainedHeight: CGFloat in [24,64,240] {
            let (audio, envelope) = retainedMixerHeights(layout, index: 0, slotHeight: retainedHeight)
            precondition(abs(audio + CGFloat(envelopeCount) * envelope - retainedHeight) < 1e-9,
                         "Retained mixer content must fill the slot with neither gaps nor overlap")
        }
    }
    print("TRACK_MIXER_AUDIO_AND_ZERO_TO_FOUR_ENVELOPE_ROWS_FILL_CURRENT_AND_RETAINED_HEIGHT_OK")
    let snapshotCache = TrackLayoutCache(), unchangedKey = TimelineRenderKey(revision: 10)
    let first = Track(clips: [AudioClip(startTime: 0, duration: 8), AudioClip(startTime: 1, duration: 2)])
    let second = Track(clips: [AudioClip(startTime: 3, duration: 2)])
    let third = Track(clips: [AudioClip(startTime: 1, duration: 5), AudioClip(startTime: 2, duration: 3), AudioClip(startTime: 3, duration: 1)])
    let beforeInsert = snapshotCache.layout([first, second], height: 64, key: unchangedKey)
    let afterInsert = snapshotCache.layout([first, second, third], height: 64, key: unchangedKey)
    precondition(afterInsert.lanes.map(\.count) == [2, 1, 3])
    precondition(afterInsert.offsets.count == 3 && afterInsert.heights.count == 3, "a new published track must immediately get a row, even before the render revision changes")
    let reordered = snapshotCache.layout([third, first, second], height: 64, key: unchangedKey)
    precondition(reordered.lanes == [afterInsert.lanes[2], afterInsert.lanes[0], afterInsert.lanes[1]], "equal scales and row count do not identify the track order")
    let reduced = snapshotCache.layout([second], height: 64, key: unchangedKey)
    precondition(reduced.lanes == [beforeInsert.lanes[1]] && reduced.offsets == [0] && reduced.heights == [64])
    let replaced = snapshotCache.layout([third], height: 64, key: unchangedKey)
    precondition(replaced.lanes == [afterInsert.lanes[2]], "switching the only track must replace its lane map")
    let empty = snapshotCache.layout([], height: 64, key: unchangedKey)
    precondition(empty.lanes.isEmpty && empty.offsets.isEmpty && empty.heights.isEmpty && empty.audioHeights.isEmpty && empty.envelopeHeights.isEmpty && empty.totalHeight == 0)
    let restored = snapshotCache.layout([first, second], height: 64, key: unchangedKey)
    precondition(restored.lanes == beforeInsert.lanes && restored.heights == beforeInsert.heights)

    var clipEdit = first
    clipEdit.clips.removeLast()
    let removedClip = snapshotCache.layout([clipEdit, second], height: 64, key: unchangedKey)
    precondition(removedClip.lanes[0].count == 1 && removedClip.lanes[0].lanes.count == 1 && removedClip.heights == [64, 64],
        "Removing an overlapping item must retire its lane before the render revision changes")
    clipEdit.clips = first.clips.reversed()
    let reorderedClips = snapshotCache.layout([clipEdit, second], height: 64, key: unchangedKey)
    precondition(reorderedClips.lanes == beforeInsert.lanes)
    clipEdit.clips[0].startTime = 20
    let movedClip = snapshotCache.layout([clipEdit, second], height: 64, key: unchangedKey)
    precondition(movedClip.lanes[0].count == 1 && movedClip.heights == [64, 64],
        "Equal clip counts and IDs cannot keep overlap geometry after a position edit")
    _ = snapshotCache.layout([first, second], height: 64, key: unchangedKey)
    print("TRACK_ROW_CACHE_SAME_REVISION_CLIP_DELETE_REORDER_RELOCATE_EXACT_GEOMETRY_OK")

    var automated = first
    automated.automation = TrackAutomation(envelopes: [.init(), .init(visible: false), .init()])
    let buildCountBeforeEnvelopeChange = LaneBuildCounter.count
    let withEnvelope = snapshotCache.layout([automated, second], height: 64, key: unchangedKey)
    precondition(withEnvelope.audioHeights == beforeInsert.heights && withEnvelope.envelopeCounts == [2, 0])
    precondition(abs(withEnvelope.envelopeHeights[0] * 3 - beforeInsert.heights[0]) < 1e-9)
    precondition(beforeInsert.visibleEnvelopeHeight(at: 0) == 0)
    precondition(withEnvelope.visibleEnvelopeHeight(at: 0) == withEnvelope.envelopeHeights[0])
    precondition(abs(withEnvelope.heights[0] - beforeInsert.heights[0] * (1 + 2.0 / 3)) < 1e-9 && withEnvelope.offsets[1] == withEnvelope.heights[0])
    automated.automation?.lanesVisible = false
    let hidden = snapshotCache.layout([automated, second], height: 64, key: unchangedKey)
    precondition(hidden.heights == beforeInsert.heights && hidden.envelopeCounts == [0, 0])
    automated.automation?.lanesVisible = true
    let reshown = snapshotCache.layout([automated, second], height: 64, key: unchangedKey)
    precondition(reshown.heights == withEnvelope.heights && reshown.audioHeights == withEnvelope.audioHeights)
    automated.automation?.enabled = false
    let disabled = snapshotCache.layout([automated, second], height: 64, key: unchangedKey)
    precondition(disabled.heights == beforeInsert.heights && disabled.envelopeCounts == [0, 0], "Env OFF closes its space below the audio row")
    precondition(LaneBuildCounter.count == buildCountBeforeEnvelopeChange, "showing or hiding envelopes must not rebuild the audio lane maps")

    automated.automation?.enabled = true
    var automatedSecond = second, automatedThird = third
    automatedSecond.automation = TrackAutomation(envelopes: [.init()])
    automatedThird.automation = TrackAutomation(envelopes: [.init(), .init(), .init()])
    let proportionalCache = TrackLayoutCache()
    let proportionalTracks = [automated, automatedSecond, automatedThird]
    let normalRows = proportionalCache.layout(proportionalTracks, height: 64, key: unchangedKey)
    let laneBuildsBeforeResize = LaneBuildCounter.count
    precondition(normalRows.lanes.map(\.count) == [2, 1, 3] && normalRows.envelopeCounts == [2, 1, 3])
    for height: CGFloat in [24, 32, 48, 64, 128, 240] {
        let rows = proportionalCache.layout(proportionalTracks, height: height, key: unchangedKey)
        var expectedOffset: CGFloat = 0
        for index in proportionalTracks.indices {
            precondition(abs(rows.envelopeHeights[index] * 3 - rows.audioHeights[index]) < 1e-9,
                         "Each envelope is one third of the complete audio area, including overlapping item lanes")
            precondition(abs(rows.heights[index] - rows.audioHeights[index] - CGFloat(rows.envelopeCounts[index]) * rows.envelopeHeights[index]) < 1e-9)
            precondition(abs(rows.offsets[index] - expectedOffset) < 1e-9)
            expectedOffset += rows.heights[index]
        }
        precondition(abs(rows.totalHeight - expectedOffset) < 1e-9)
    }
    var individuallyResized = proportionalTracks
    individuallyResized[0].heightScale = 2
    let doubled = proportionalCache.layout(individuallyResized, height: 64, key: unchangedKey)
    precondition(abs(doubled.audioHeights[0] - normalRows.audioHeights[0] * 2) < 1e-9 && abs(doubled.envelopeHeights[0] - normalRows.envelopeHeights[0] * 2) < 1e-9,
                 "Individual resize scales both audio and envelope areas by the same proportion")
    precondition(doubled.audioHeights[1] == normalRows.audioHeights[1] && doubled.envelopeHeights[1] == normalRows.envelopeHeights[1])
    precondition(doubled.offsets[1] == doubled.heights[0] && LaneBuildCounter.count == laneBuildsBeforeResize)
    print("ENVELOPE_ONE_THIRD_AUDIO_HEIGHT_GLOBAL_INDIVIDUAL_RESIZE_OVERLAP_OFFSETS_LANE_REUSE_OK")
    print("TRACK_ROW_CACHE_INSERT_REORDER_REDUCE_REPLACE_CLEAR_SAME_REVISION_ENVELOPE_VISIBILITY_AUDIO_HEIGHT_OK")
    print("REMOTE_HEIGHT_RATIO_ROUNDTRIP_OVERLAPS_COMPACT_REGION_OK")
    print("TRACK_HEIGHT_SHARED_GEOMETRY_OVERLAPS_INDIVIDUAL_PREVIEW_LANE_CACHE_GLOBAL_RATIOS_BOUNDS_ACTIVE_RECORDING_OK")
}

// Non-uniform rows include overlap lanes, envelopes and hidden rows.
let heightRows = [100.0, 0, 150, 80, 120]
let enlargedRows = [200.0, 0, 300, 160, 240]
let firstVisibleAnchor = TrackHeightGeometry.ScrollAnchor(heights: heightRows, offset: 175, selected: nil)!
precondition(firstVisibleAnchor.row == 2 && firstVisibleAnchor.offset(heights: enlargedRows) == 350)
let selectedHeightAnchor = TrackHeightGeometry.ScrollAnchor(heights: heightRows, offset: 175, selected: 3)!
precondition(selectedHeightAnchor.screenY == 75 && selectedHeightAnchor.offset(heights: enlargedRows) == 425)
let shrunkAnchor = TrackHeightGeometry.ScrollAnchor(heights: enlargedRows, offset: 425, selected: 3)!
precondition(shrunkAnchor.offset(heights: heightRows) == 175, "A reverse zoom must return to the same screen position")
precondition(TrackHeightGeometry.ScrollAnchor(heights: heightRows, offset: 175, selected: 1)!.row == 2)
precondition(TrackHeightGeometry.ScrollAnchor(heights: [], offset: 0, selected: nil) == nil)
print("TRACK_HEIGHT_SCROLL_ANCHOR_SELECTED_VISIBLE_HIDDEN_AND_REVERSE_OK")

for extra in [0.0, 6.05] {
    for height in [96.0, 81, 80, 73, 72, 48, 34, 33, 24, 64, 96] {
        let layout = TrackHeightGeometry.teleprompterLayout(rowHeight: height, extraButtonHeight: extra)
        precondition(layout.showsButtons == (height >= 73 + extra))
        precondition((layout.faderHeight > 0) == (height >= 34))
        if layout.showsButtons {
            precondition(layout.faderTop == TrackHeightGeometry.teleprompterFaderTop + extra)
            precondition(layout.faderTop + layout.faderHeight <= height - 23)
        } else if layout.faderHeight > 0 {
            precondition(layout.faderTop + layout.faderHeight == height - 1)
        }
    }
}
