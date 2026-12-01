import XCTest
@testable import JarasApplication

final class TimelineMarkerTests: XCTestCase {
    func testProgramChangeHeadsClipToRootRegionWithoutCollapsingStacks() {
        var song = Project.empty(name: "PC heads").songs[0]
        let root = Part(id: UUID(), name: "Root", startTime: 10, endTime: 20)
        let child = Part(id: UUID(), name: "Child", startTime: 12, endTime: 15, parentRegionID: root.id)
        song.parts = [root, child]
        let markers = (0..<6).map { ProgramChangeMarker(id: UUID(), position: 19.5, program: $0, channel: 1) }
        XCTAssertEqual(ProgramChangeLayout(markers).count, 6)
        for marker in markers {
            XCTAssertEqual(song.programChangeHeadWidth(at: marker.position, naturalWidth: 120, scale: 100), 50)
            XCTAssertEqual(song.programChangeHeadWidth(at: marker.position, naturalWidth: 120, scale: 20), 0)
        }
        XCTAssertEqual(song.programChangeHeadWidth(at: 14.5, naturalWidth: 120, scale: 100), 120)
        XCTAssertEqual(song.programChangeHeadWidth(at: 20, naturalWidth: 120, scale: 100), 120)
        song.parts.append(Part(id: UUID(), name: "Overlap", startTime: 18, endTime: 19.75))
        XCTAssertEqual(song.programChangeHeadWidth(at: 19.5, naturalWidth: 120, scale: 100), 25)
    }
    func testForwardTempoHeadsUseSpaceUntilNextMarker() {
        let first = TimelineMarker(id: UUID(), name: "Tempo", position: 10, color: 0x999999, tempoBPM: 120)
        let second = TimelineMarker(id: UUID(), name: "Tempo", position: 12, color: 0x999999, tempoBPM: 90)
        let heads = TimelineMarker.flagWidths([second, first], scale: 20, widths: [first.id: 50, second.id: 50])
        XCTAssertEqual(heads[first.id], 37); XCTAssertEqual(heads[second.id], 60)
        XCTAssertLessThan(first.position * 20 + heads[first.id]!, second.position * 20)
    }
    func testLeftFacingTempoHeadsUseTheSpaceBeforeTheirOwnLine() {
        let origin = TimelineMarker(id: UUID(), name: "Tempo", position: 0, color: 0x999999, tempoBPM: 120)
        let first = TimelineMarker(id: UUID(), name: "Tempo", position: 10, color: 0x999999, tempoBPM: 120)
        let second = TimelineMarker(id: UUID(), name: "Tempo", position: 12, color: 0x999999, tempoBPM: 120)
        let measured = [origin.id: 50.0, first.id: 50.0, second.id: 50.0]
        let heads = TimelineMarker.flagWidths([second, origin, first], scale: 20, widths: measured, facesLeft: true)
        XCTAssertEqual(heads[origin.id], 60)
        XCTAssertEqual(heads[first.id], 60)
        XCTAssertEqual(heads[second.id], 37)
        XCTAssertGreaterThanOrEqual(10 * 20 - heads[first.id]!, heads[origin.id]! + 3)
        XCTAssertEqual(12 * 20 - heads[second.id]!, 10 * 20 + 3)
    }
    func testLastFlagNeverCrossesItsNormalOrUnifiedRegionEnd() {
        var song = Project.empty(name: "Flags").songs[0]
        let ordinary = Part(id: UUID(), name: "Normal", startTime: 10, endTime: 15)
        let special = Part(id: UUID(), name: "Special", startTime: 20, endTime: 30)
        let child = Part(id: UUID(), name: "Child", startTime: 25, endTime: 30, parentRegionID: special.id)
        let normalMarker = TimelineMarker(id: UUID(), name: "Normal", position: 14, color: 0x55ff99)
        let unifiedMarker = TimelineMarker(id: UUID(), name: "Child", position: 29, color: 0x55ff99, unifiedRegionID: special.id, sourceRegionID: child.id)
        let outside = TimelineMarker(id: UUID(), name: "Outside", position: 40, color: 0x55ff99)
        song.parts = [ordinary, special, child]; song.markers = [normalMarker, unifiedMarker, outside]
        let measured = Dictionary(uniqueKeysWithValues: song.markers!.map { ($0.id, 140.0) })
        let result = TimelineMarker.flagWidths(song.markers!, scale: 50, widths: measured, regionEnds: song.markerRegionEnds)
        XCTAssertEqual(result[normalMarker.id], 50)
        XCTAssertEqual(result[unifiedMarker.id], 50)
        XCTAssertEqual(result[outside.id], 150, "an independent marker outside every region keeps its normal flag")
        let distant = TimelineMarker.flagWidths(song.markers!, scale: 10, widths: measured, regionEnds: song.markerRegionEnds)
        XCTAssertNil(distant[normalMarker.id]); XCTAssertNil(distant[unifiedMarker.id])
        XCTAssertEqual(distant[outside.id], 150)
    }
    func testNamesYieldToRightMarkerAndReappearWithZoom() {
        let left = TimelineMarker(id: UUID(), name: "Entrada", position: 10, color: 0x00ff00)
        let right = TimelineMarker(id: UUID(), name: "Refrão", position: 12, color: 0xffff00)
        let widths = [left.id: 50.0, right.id: 50.0]
        XCTAssertEqual(Set(TimelineMarker.flagWidths([right, left], scale: 10, widths: widths).keys), [right.id])
        XCTAssertEqual(Set(TimelineMarker.flagWidths([right, left], scale: 50, widths: widths).keys), [left.id, right.id])
        XCTAssertEqual(TimelineMarker.flagWidths([left, right], scale: 20, widths: widths)[left.id], 37)
        XCTAssertEqual(TimelineMarker.flagWidths([left, right], scale: 50, widths: widths)[left.id], 60)
        var coincident = right; coincident.position = left.position
        XCTAssertEqual(Set(TimelineMarker.flagWidths([left, coincident], scale: 100, widths: widths).keys), [right.id])
    }
    func testPartsStopAtTheNextPartOrUnifiedSongBoundary() {
        var song = Project.empty(name: "Arrangement").songs[0]
        let ordinary = Part(id: UUID(), name: "Ordinary", startTime: 0, endTime: 20)
        let root = Part(id: UUID(), name: "Unified", startTime: 20, endTime: 60)
        let child = Part(id: UUID(), name: "Next song", startTime: 42, endTime: 60, parentRegionID: root.id)
        let boundary = TimelineMarker(id: UUID(), name: child.name, position: 40, color: 0,
                                      unifiedRegionID: root.id, sourceRegionID: child.id)
        let intro = TimelineMarker(id: UUID(), name: "Intro", position: 2, color: 0, section: true)
        let added = TimelineMarker(id: UUID(), name: "Chorus", position: 12, color: 0, section: true)
        let verse = TimelineMarker(id: UUID(), name: "Verse", position: 27, color: 0, section: true, loopSection: true)
        let outro = TimelineMarker(id: UUID(), name: "Outro", position: 47, color: 0, section: true)
        let cue = TimelineMarker(id: UUID(), name: "Cue", position: 31, color: 0)
        song.duration = 60
        song.parts = [ordinary, root, child]
        song.markers = [outro, cue, intro, boundary, verse]
        XCTAssertEqual(song.sectionMarkerEnds, [intro.id:20, verse.id:40, outro.id:60])
        song.markers?.append(added)
        XCTAssertEqual(song.sectionMarkerEnds, [intro.id:12, added.id:20, verse.id:40, outro.id:60])
    }

    func testPartsReclaimTheFullSongWhenTheNextPartIsRemoved() {
        var song = Project.empty(name: "Arrangement").songs[0]
        let first = Part(id: UUID(), name: "First", startTime: 0, endTime: 24)
        let overlapping = Part(id: UUID(), name: "Second", startTime: 12, endTime: 40)
        song.parts = [first, overlapping]
        song.duration = 90
        let start = TimelineMarker(id: UUID(), name: "Start", position: 3, color: 0, regionOwnerID: first.id, section: true)
        let loop = TimelineMarker(id: UUID(), name: "Loop", position: 8, color: 0, regionOwnerID: first.id, section: true, loopSection: true)
        let otherSong = TimelineMarker(id: UUID(), name: "Second", position: 16, color: 0, regionOwnerID: overlapping.id, section: true)
        let cue = TimelineMarker(id: UUID(), name: "Cue", position: 20, color: 0)
        song.markers = [start, loop, cue, otherSong]
        XCTAssertEqual(song.sectionMarkerEnds, [start.id: 8, loop.id: 24, otherSong.id: 40])
        song.markers?.removeAll { $0.id == loop.id }
        XCTAssertEqual(song.sectionMarkerEnds, [start.id: 24, otherSong.id: 40])
    }

    func testOlderUnifiedSongUsesChildStartWithoutALinkedFlag() {
        var song = Project.empty(name: "Legacy arrangement").songs[0]
        let root = Part(id: UUID(), name: "Unified", startTime: 0, endTime: 60)
        let child = Part(id: UUID(), name: "Next song", startTime: 32, endTime: 54, parentRegionID: root.id)
        song.parts = [root, child]
        song.duration = 60
        let first = TimelineMarker(id: UUID(), name: "Loop", position: 10, color: 0, section: true, loopSection: true)
        let second = TimelineMarker(id: UUID(), name: "Outro", position: 35, color: 0, section: true)
        song.markers = [first, second]
        XCTAssertEqual(song.sectionMarkerEnds, [first.id: 32, second.id: 60])
    }

    func testLegacyDocumentMigratesPartsAndNumberedLoopMarkers() throws {
        var project = Project.empty(name: "Legacy cues")
        project.songs[0].duration = 60
        project.songs[0].parts = [Part(id: UUID(), name: "Song", startTime: 0, endTime: 60)]
        let names = ["$ Verse", "*Loop A", "*1", "*2 Chorus", "*3", "*4 Bridge"]
        let markers = names.enumerated().map {
            TimelineMarker(id: UUID(), name: $0.element, position: Double($0.offset + 1), color: 0x66cc33)
        }
        project.songs[0].markers = markers
        let decoded = try ProjectDocumentCodec.decode(JSONEncoder().encode(project))
        let migrated = try XCTUnwrap(decoded.songs[0].markers)
        XCTAssertEqual(migrated.map(\.id), markers.map(\.id))
        XCTAssertEqual(migrated.map(\.name), ["Verse", "Loop A", "Loop 1", "Chorus", "Loop 3", "Bridge"])
        XCTAssertTrue(migrated.allSatisfy(\.isArrangementMarker))
        XCTAssertEqual(migrated.map(\.isLoopSection), [false, true, true, true, true, true])
        XCTAssertEqual(migrated.first?.color, 0x66cc33)
        XCTAssertTrue(migrated.dropFirst().allSatisfy { $0.color == TimelineMarker.loopSectionColor })
    }

    func testMarkerPersistsWithUnicodeNameAndRejectsInvalidValues() throws {
        var project = Project.empty(name: "Markers")
        let marker = TimelineMarker(id: UUID(), name: String(repeating: "á", count: 255) + "🎸", position: 30, color: 0xffaa00)
        project.songs[0].markers = [marker]
        try project.validate()
        let decoded = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        XCTAssertEqual(decoded.songs[0].markers, [marker])
        project.songs[0].markers?[0].name += "8"
        XCTAssertThrowsError(try project.validate())
        project.songs[0].markers = [marker]
        project.songs[0].markers?[0].position = -1
        XCTAssertThrowsError(try project.validate())
    }
}
