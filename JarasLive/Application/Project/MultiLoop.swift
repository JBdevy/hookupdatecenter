import Foundation

public struct MultiLoopTrack: Codable, Equatable, Identifiable, Sendable {
    // A stable sentinel denotes the master; real tracks retain their UUIDs.
    public static let masterID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    public var id: UUID
    public var gain: Double = 1
    public var autoFader = false
    public var mute = false
    public var solo = false
    public init(id: UUID, gain: Double = 1) { self.id = id; self.gain = gain }
}

/// Editor-only state: changing a selection never changes the saved loop rules.
public struct MultiLoopTrackSelection {
    public private(set) var ids: Set<UUID> = []
    public private(set) var anchor: UUID?
    public init() {}
    public mutating func select(_ id: UUID, ordered: [UUID], extending: Bool = false, additive: Bool = false) {
        let available = Set(ordered)
        ids.formIntersection(available)
        guard available.contains(id) else { return }
        if extending, let anchor, let first = ordered.firstIndex(of: anchor), let last = ordered.firstIndex(of: id) {
            let range = Set(ordered[min(first, last)...max(first, last)])
            ids = additive ? ids.union(range) : range
        } else {
            if additive { if !ids.insert(id).inserted { ids.remove(id) } }
            else { ids = [id] }
            anchor = id
        }
    }
    public mutating func targets(for id: UUID) -> Set<UUID> {
        if !ids.contains(id) { ids = [id]; anchor = id }
        return ids
    }
}

/// Keep the starting balance throughout a gesture, including after a fader
/// reaches its ceiling and the pointer moves back in the other direction.
public struct MultiLoopGainDrag {
    public let source: UUID
    private let start: [UUID: Double]
    private let ceilings: [UUID: Double]
    public init(source: UUID, targets: Set<UUID>, rules: [MultiLoopTrack], ceilings: [UUID: Double]) {
        self.source = source; self.ceilings = ceilings
        start = Dictionary(uniqueKeysWithValues: rules.filter { targets.contains($0.id) }.map {
            ($0.id, min(max(0, ceilings[$0.id] ?? 0), max(0, $0.gain)))
        })
    }
    public func gains(at value: Double) -> [UUID: Double] {
        guard value.isFinite, let original = start[source] else { return [:] }
        let requested = max(0, value)
        let ratio = requested / max(0.000001, original)
        return start.mapValues { max(0.000001, $0) * ratio }.map { id, gain in
            (id, min(max(0, ceilings[id] ?? 0), id == source ? requested : gain))
        }.reduce(into: [:]) { $0[$1.0] = $1.1 }
    }
}
public struct MultiLoop: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var marker1: UUID
    public var marker2: UUID
    public var fadeSeconds: Double = 3
    public var tracks: [MultiLoopTrack] = []
    public var enabled: Bool?
    // Retained only for document compatibility; the per-track controls own M/S.
    public var mixerEnabled: Bool?
    public var isEnabled: Bool { enabled ?? true }
    public var usesMixer: Bool { true }
    public init(name: String, marker1: UUID, marker2: UUID) {
        self.name = name; self.marker1 = marker1; self.marker2 = marker2
    }
    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              marker1 != marker2, fadeSeconds.isFinite, (1...5).contains(fadeSeconds),
              Set(tracks.map(\.id)).count == tracks.count,
              tracks.allSatisfy({ $0.gain.isFinite && $0.gain >= 0 && $0.gain <= pow(10, 12.0 / 20) }) else {
            throw ProjectError.invalid("Invalid multiloop")
        }
    }
}
public struct MultiLoopPlayback: Codable, Equatable, Sendable {
    public var id: UUID
    public var start: Double
    public var end: Double
    public var amount: Double
    public var gates: Bool
    public var released: Bool
    public var tracks: [MultiLoopTrack]
}

/// Separate the non-destructive audio envelope from legacy linked-fader rules.
/// Conflicting rules on a linked pair retain the ordinary mixer path, whose
/// shared fader semantics must not be replaced by two independent envelopes.
public struct MultiLoopGainPlan {
    public private(set) var internalRules: [UUID: MultiLoopTrack] = [:]
    public private(set) var legacyVolumeTargets: Set<UUID> = []
    public init(loop: MultiLoopPlayback? = nil, tracks: [Track] = []) {
        guard let loop else { return }
        let rules = Dictionary(uniqueKeysWithValues: loop.tracks.map { ($0.id, $0) })
        let linked = Dictionary(uniqueKeysWithValues: tracks.compactMap { track in
            track.stereoLink.map { (track.id, $0.partner) }
        })
        for rule in loop.tracks where rule.autoFader {
            if let partner = linked[rule.id], linked[partner] == rule.id {
                if let other = rules[partner], !other.autoFader || other.gain != rule.gain {
                    legacyVolumeTargets.formUnion([rule.id, partner])
                } else {
                    internalRules[rule.id] = rule
                    internalRules[partner] = rules[partner] ?? rule
                }
            } else { internalRules[rule.id] = rule }
        }
        for id in legacyVolumeTargets { internalRules[id] = nil }
    }
}
public extension Song {
    func multiLoopsBypassed(in region: Part) -> Bool {
        region.totalLoop == true || region.parentRegionID.map { parent in parts.contains { $0.id == parent && $0.totalLoop == true } } == true
    }
    func multiLoopConflicts(_ candidate: MultiLoop, replacingRegion: UUID? = nil, replacement: [MultiLoop]? = nil) -> Bool {
        let positions = Dictionary(uniqueKeysWithValues: (markers ?? []).map { ($0.id, $0.position) })
        guard let start = positions[candidate.marker1], let end = positions[candidate.marker2], start < end else { return false }
        let saved = parts.flatMap { $0.multiLoops ?? [] }
        let unchangedCandidate = saved.contains { $0.id == candidate.id && $0.marker1 == candidate.marker1 && $0.marker2 == candidate.marker2 }
        for region in parts {
            for loop in (region.id == replacingRegion ? replacement : nil) ?? region.multiLoops ?? [] where loop.id != candidate.id {
                guard let a = positions[loop.marker1], let b = positions[loop.marker2] else { continue }
                // Imported VS Hook slots may overlap. Editing their activation or
                // mixer presets preserves those pairs; new overlapping pairs are
                // still rejected by the CatLive editor.
                if unchangedCandidate && saved.contains(where: { $0.id == loop.id && $0.marker1 == loop.marker1 && $0.marker2 == loop.marker2 }) { continue }
                if max(start, a) < min(end, b) - 0.000001 { return true }
            }
        }
        return false
    }
    func multiLoopMarkers(in region: Part) -> [TimelineMarker] {
        guard !parts.contains(where: { $0.parentRegionID == region.id }) else { return [] }
        return (markers ?? []).filter { $0.isLoopSection && $0.position >= region.startTime && $0.position <= region.endTime }
            .sorted { $0.position == $1.position ? $0.id.uuidString < $1.id.uuidString : $0.position < $1.position }
    }
}

public extension MultiLoopPlayback {
    func gain(_ original: Double, rule: MultiLoopTrack?) -> Double {
        guard let rule, rule.autoFader else { return original }
        return original + (min(original, rule.gain) - original) * min(1, max(0, amount))
    }
    func projectionSong(_ song: Song) -> Song {
        guard gates else { return song }
        let rules = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
        let hasSolo = tracks.contains { $0.solo && $0.id != MultiLoopTrack.masterID }
        var result = song
        for i in result.tracks.indices where result.tracks[i].kind != .standard {
            let rule = rules[result.tracks[i].id]
            result.tracks[i].mute = result.tracks[i].mute || rule?.mute == true || (hasSolo && rule?.solo != true)
            result.tracks[i].volume = gain(result.tracks[i].volume, rule: rule)
        }
        return result
    }
}

public extension Project {
    /// Existing saved loops keep their endpoints after the marker-type change.
    mutating func promoteLoopSectionMarkers() {
        for s in songs.indices {
            let ids = Set(songs[s].parts.flatMap { $0.multiLoops ?? [] }.flatMap { [$0.marker1, $0.marker2] })
            guard var markers = songs[s].markers else { continue }
            for i in markers.indices where !markers[i].isTempo {
                if markers[i].unifiedRegionID == nil, markers[i].sourceRegionID == nil { markers[i].applySectionPrefix() }
                if ids.contains(markers[i].id) { markers[i].section = true; markers[i].loopSection = true }
                if markers[i].isLoopSection { markers[i].color = TimelineMarker.loopSectionColor }
            }
            songs[s].markers = markers
        }
    }
}

public extension Song {
    /// Ignore Next can keep the previous song audible after the next song's
    /// region begins. Its identity, rather than the head position, owns cues.
    func sectionPlaybackRegion(for transport: TransportState) -> Part? {
        if transport.ignoreNextEnd != nil, let owner = transport.ignoreNextRegionId,
           let region = parts.first(where: { $0.id == owner }) { return region }
        var selected: Part?
        for region in parts where transport.position >= region.startTime && transport.position < region.endTime {
            guard let previous = selected else { selected = region; continue }
            if (region.parentRegionID != nil && previous.parentRegionID == nil) ||
                ((region.parentRegionID != nil) == (previous.parentRegionID != nil) &&
                 region.endTime - region.startTime < previous.endTime - previous.startTime) { selected = region }
        }
        return selected
    }
    /// Shared by the countdown and native audio pre-scheduler. Song end is a
    /// real seek boundary even when no additional section marker exists.
    func nextSectionTrigger(for transport: TransportState) -> Double? {
        guard transport.playing, let region = sectionPlaybackRegion(for: transport) else { return nil }
        if transport.queuedSectionMarkerId != nil, let id = transport.automaticSectionTriggerId {
            guard let marker = markers?.first(where: { $0.id == id && $0.isSection }),
                  marker.position > transport.position + 1e-9,
                  marker.position <= (transport.ignoreNextEnd ?? region.endTime) else { return nil }
            return marker.position
        }
        var trigger = transport.ignoreNextEnd ?? region.endTime
        guard trigger > transport.position + 1e-9 else { return nil }
        for marker in markers ?? [] where marker.isSection && !marker.isTempo {
            if let ignoredAfter = transport.ignoreNextAfter, marker.position >= ignoredAfter,
               marker.regionOwnerID != region.id { continue }
            if marker.position > transport.position + 1e-9 && marker.position <= region.endTime && marker.position < trigger {
                trigger = marker.position
            }
        }
        return trigger
    }
    /// A region ID addresses its current start, including after moving the region.
    func sectionDestinationPosition(_ id: UUID) -> Double? {
        if let region = parts.first(where: { $0.id == id }) { return region.startTime }
        return markers?.first(where: { $0.id == id && $0.isSection && !$0.isTempo })?.position
    }
}
