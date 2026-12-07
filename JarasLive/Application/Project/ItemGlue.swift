import Foundation

public struct GluedItemReplacement: Sendable {
    public let track: UUID
    public let originals: [AudioClip]
    public let rendered: AudioClip
    public init(track: UUID, originals: [AudioClip], rendered: AudioClip) {
        self.track = track; self.originals = originals; self.rendered = rendered
    }
}

extension Song {
    func freezeItemTitle(_ id: UUID) -> String? {
        for track in tracks where track.freezeSource == nil {
            if track.frozenItems?.contains(where: { $0.originalID == id || $0.renderID == id }) == true { return "Unfreeze Item" }
        }
        for track in tracks where track.freezeSource == nil && track.kind == .standard {
            if let clip = track.clips.first(where: { $0.id == id }), clip.canFreeze(on: track) { return "Freeze Item" }
        }
        return nil
    }

    func itemsToFreeze(_ ids: Set<UUID>) -> [(track: Track, items: [AudioClip])] {
        let links = tracks.flatMap { $0.frozenItems ?? [] }
        let blocked = Set(links.map(\.originalID)).union(links.map(\.renderID))
        return tracks.compactMap { track in
            guard track.kind == .standard, track.freezeSource == nil else { return nil }
            let items = track.clips.filter { ids.contains($0.id) && !blocked.contains($0.id) && $0.canFreeze(on: track) }
            return items.isEmpty ? nil : (track, items)
        }
    }

    mutating func installFrozenItems(_ replacements: [GluedItemReplacement]) throws {
        let grouped = Dictionary(grouping: replacements, by: \.track)
        var names = GridItemNames(tracks)
        var routes: [UUID: TrackRouting] = [:]
        let connections = trackConnections
        // Validate the complete operation before changing any original.
        for (id, items) in grouped {
            guard let source = tracks.first(where: { $0.id == id }), items.allSatisfy({
                $0.originals.count == 1 && source.clips.contains($0.originals[0])
            }) else { throw ProjectError.invalid("The selected items changed while freezing.") }
        }
        for index in tracks.indices.reversed() {
            let source = tracks[index]
            guard let items = grouped[source.id] else { continue }
            var output = Track(id: UUID(), name: source.name + " (Freeze)", role: .other)
            output.volume = source.volume; output.pan = source.pan; output.mute = source.mute; output.solo = source.solo
            output.parentTrackID = source.parentTrackID; output.phaseInverted = source.phaseInverted
            output.output = source.output; output.patch = source.patch; output.secondaryPatch = source.secondaryPatch
            output.outputs = source.outputs; output.color = source.color; output.heightScale = source.heightScale
            output.stackedStems = source.stackedStems; output.instrumentIcon = source.instrumentIcon
            if var mix = source.automation {
                mix.envelopes.removeAll { $0.target.kind == .nativeFX || $0.target.kind == .externalFX }
                for i in mix.envelopes.indices {
                    mix.envelopes[i].id = UUID()
                    for j in mix.envelopes[i].points.indices { mix.envelopes[i].points[j].id = UUID() }
                }
                output.automation = mix
            }
            var sends = source.routing ?? TrackRouting()
            sends.receives = []; sends.mainReceiveSlot = nil
            for edge in connections where edge.source == source.id && !sends.transmitters.contains(edge.destination) {
                sends.transmitters.append(edge.destination)
            }
            if !sends.transmitters.compactMap({ $0 }).isEmpty { routes[output.id] = sends }
            var links: [ItemFreezeLink] = []
            for item in items {
                let original = item.originals[0]
                var clip = item.rendered
                clip.name = names.allocate(original.name + " (Freeze)")
                clip.muted = original.muted; clip.recordingLane = original.recordingLane; clip.regionOwnerID = original.regionOwnerID
                output.clips.append(clip)
                links.append(.init(originalID: original.id, renderID: clip.id, wasMuted: original.muted == true))
            }
            let originals = Set(links.map(\.originalID))
            for i in tracks[index].clips.indices where originals.contains(tracks[index].clips[i].id) { tracks[index].clips[i].muted = true }
            output.frozenItems = links
            // Insert after any children so a folder's existing block stays contiguous.
            let children = TrackHierarchy(tracks).descendants(of: source.id)
            var insertion = index + 1
            while insertion < tracks.count && children.contains(tracks[insertion].id) { insertion += 1 }
            tracks.insert(output, at: insertion)
        }
        if !routes.isEmpty { _ = applyReciprocalRouting(routes) }
    }

    mutating func unfreezeItems(_ ids: Set<UUID>) throws {
        let links = tracks.filter { $0.freezeSource == nil }.flatMap { $0.frozenItems ?? [] }
            .filter { ids.contains($0.originalID) || ids.contains($0.renderID) }
        let originals = Set(tracks.flatMap { $0.clips.map(\.id) })
        guard !links.isEmpty, links.allSatisfy({ originals.contains($0.originalID) }) else {
            throw ProjectError.invalid("The original item is unavailable.")
        }
        let rendered = Set(links.map(\.renderID))
        let muted = Dictionary(links.map { ($0.originalID, $0.wasMuted) }, uniquingKeysWith: { first, _ in first })
        let parents = Set(tracks.compactMap(\.parentTrackID))
        var empty = Set<UUID>()
        for i in tracks.indices {
            tracks[i].clips.removeAll { rendered.contains($0.id) }
            for j in tracks[i].clips.indices {
                if let value = muted[tracks[i].clips[j].id] { tracks[i].clips[j].muted = value }
            }
            guard tracks[i].frozenItems?.contains(where: { rendered.contains($0.renderID) }) == true else { continue }
            tracks[i].frozenItems?.removeAll { rendered.contains($0.renderID) }
            if tracks[i].frozenItems?.isEmpty == true {
                tracks[i].frozenItems = nil
                if tracks[i].clips.isEmpty && !parents.contains(tracks[i].id) { empty.insert(tracks[i].id) }
            }
        }
        if !empty.isEmpty {
            _ = applyReciprocalRouting(Dictionary(uniqueKeysWithValues: empty.map { ($0, TrackRouting()) }))
            tracks.removeAll { empty.contains($0.id) }
        }
    }
}

private extension AudioClip {
    func canFreeze(on track: Track) -> Bool {
        duration > 0 && text == nil && !isProjectionMedia && !isImage && (midi != nil || (audioFile ?? track.audioFile) != nil)
    }
}

/// A single new source spans the selected items on one track. Different source
/// paths cannot share one resulting item without changing their processing.
public enum ItemGlue {
    public static func validate(track: Track, clips: [AudioClip]) throws {
        guard track.kind == .standard, !clips.isEmpty,
              Set(clips.map(\.id)).count == clips.count,
              clips.allSatisfy({ $0.duration > 0 && $0.startTime.isFinite && $0.duration.isFinite }) else {
            throw ProjectError.invalid("Select audio or MIDI items to unify.")
        }
        guard clips.allSatisfy({ $0.midi != nil || ($0.audioFile ?? track.audioFile) != nil }) else {
            throw ProjectError.invalid("Select audio or MIDI items to unify.")
        }
    }

    public static func midi(song: Song, track: Track, clips: [AudioClip]) throws -> AudioClip {
        try validate(track: track, clips: clips)
        guard clips.allSatisfy({ $0.midi != nil }) else { throw ProjectError.invalid("Select MIDI items to unify.") }
        if clips.count == 1 {
            // Nothing has to be flattened: retaining the original source clock
            // also retains its take FX state, loops, trims and envelope mapping.
            var result = clips[0]; result.id = UUID(); return result
        }
        guard clips.allSatisfy({ clip in
            (clip.fx?.inserted.isEmpty != false) && (clip.automation?.envelopes.isEmpty != false) &&
            (clip.pan ?? 0) == 0 && clip.phaseInverted != true && (clip.normalizationGain ?? 1) == 1 &&
            (clip.channelMode ?? 0) == 0 && (clip.fadeIn ?? 0) == 0 && (clip.fadeOut ?? 0) == 0 && (clip.pitchSemitones ?? 0) == 0
        }) else {
            throw ProjectError.invalid("These MIDI items have independent take effects, envelopes or mix settings. Re-render them as audio before unifying to preserve their sound.")
        }
        let ordered = clips.sorted { $0.startTime == $1.startTime ? $0.id.uuidString < $1.id.uuidString : $0.startTime < $1.startTime }
        let start = ordered[0].startTime, end = ordered.map { $0.startTime + $0.duration }.max()!
        let allMuted = ordered.allSatisfy { $0.muted == true }
        var result = AudioClip(id: UUID(), name: ordered[0].name, startTime: start, duration: end - start,
                               muted: allMuted ? true : nil, recordingLane: ordered[0].recordingLane)
        // Invert the new item's tempo map so its playback reproduces each old
        // item's audible positions, including source trims and stretched notes.
        let segments = song.tempoAudioSegments(result)
        func beat(_ position: Double) -> Double {
            var low = 0, high = segments.count
            while low < high { let mid = (low + high) / 2; if segments[mid].startTime <= position { low = mid + 1 } else { high = mid } }
            guard low > 0 else { return 0 }
            let segment = segments[low - 1]
            return max(0, segment.sourceOffset + (min(end, position) - segment.startTime) * segment.audioRate) * 2
        }
        var notes: [MIDINote] = []
        for var clip in ordered {
            if allMuted { clip.muted = false }
            for note in song.midiPlaybackNotes(in: clip) {
                let begin = beat(note.start), finish = beat(note.end)
                guard finish > begin else { continue }
                notes.append(MIDINote(start: begin, length: finish - begin, pitch: note.pitch, velocity: note.velocity, channel: note.channel))
            }
        }
        notes.sort { $0.start == $1.start ? ($0.channel == $1.channel ? $0.pitch < $1.pitch : $0.channel < $1.channel) : $0.start < $1.start }
        result.midi = MIDIItem(notes: notes, sourceBPM: 120, grid: ordered[0].midi!.grid)
        try result.midi!.validate()
        return result
    }
}
