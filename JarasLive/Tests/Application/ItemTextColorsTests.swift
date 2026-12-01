import XCTest
@testable import JarasApplication
final class ItemTextColorsTests: XCTestCase {
    func testTeleprompterChordsTransposeAndKeepAccidentalFamily() {
        func render(_ text: String, _ shift: Int, unicodeFlats: Bool = false) -> String {
            ItemTextColors.plain(TeleprompterChordNotation.render(text, semitones: shift, unicodeFlats: unicodeFlats))
        }
        let source = "🎵 {D# G} {F#} {Fb Cb} {C♭} {D7} {{G}} {G"
        XCTAssertEqual(render(source, 2), "🎵 F A G# Gb Db D♭ {D7} {{G}} {G")
        XCTAssertEqual(render("{D#} {G}", 1), "E G#")
        XCTAssertEqual(render("{G}", -2), "F")
        XCTAssertEqual(render("{Cb E#}", -12), "Cb E#")
        XCTAssertEqual(render("{Gb}", 2, unicodeFlats: true), "A♭")
    }

    func testTeleprompterChordsKeepColoredColumnsAndUpdateWithTuner() {
        let color: UInt32 = 0xff4040
        let first = ItemTextColors.encode([.init(text: "🎵 {"), .init(text: "D", color: color),
                                           .init(text: "#} letra "), .init(text: "{C7}", color: color)])
        let source = ItemTextColors.encodeColumns([first, "{Eb}"])
        var caption = TeleprompterChordNotation.Caption()
        let rendered = caption.update(source, semitones: 1, uppercase: true)
        let columns = ItemTextColors.columns(rendered)
        XCTAssertEqual(columns.count, 2)
        XCTAssertEqual(ItemTextColors.runs(columns[0]), [.init(text: "🎵 "), .init(text: "E", color: color),
                                                         .init(text: " letra "), .init(text: "{C7}", color: color)])
        XCTAssertEqual(ItemTextColors.plain(rendered), "🎵 E letra {C7}\nE")
        XCTAssertEqual(ItemTextColors.plain(caption.update(source, semitones: 0, uppercase: true)), "🎵 D# letra {C7}\nE♭")
        XCTAssertEqual(ItemTextColors.plain(source), "🎵 {D#} letra {C7}\n{Eb}")
        XCTAssertEqual(ItemTextColors.runs(TeleprompterChordNotation.gridPreview("{D#} {C7}")),
                       [.init(text: "D# {C7}")])
        XCTAssertEqual(ItemTextColors.runs(TeleprompterChordNotation.gridPreview(first)),
                       [.init(text: "🎵 "), .init(text: "D", color: color),
                        .init(text: "# letra "), .init(text: "{C7}", color: color)])
        let splitNote = ItemTextColors.encode([.init(text: "{"), .init(text: "F", color: color),
                                               .init(text: "#", color: 0x5894ff), .init(text: "}")])
        XCTAssertEqual(ItemTextColors.runs(TeleprompterChordNotation.render(splitNote, semitones: 2)),
                       [.init(text: "G", color: color), .init(text: "#", color: 0x5894ff)])
    }

    func testGridPreviewTracksTheItemsRegionAndRefreshesAfterTunerEdits() {
        var song = Project.empty(name: "Chords").songs[0]
        song.parts = [
            Part(id: UUID(), name: "First", startTime: 0, endTime: 10, pitchSemitones: 1),
            Part(id: UUID(), name: "Second", startTime: 10, endTime: 20, pitchSemitones: -2)
        ]
        let input = "{D# G} {C7}"
        func preview(at start: Double) -> String {
            ItemTextColors.plain(TeleprompterChordNotation.gridPreview(input, at: start, in: song))
        }
        XCTAssertEqual(preview(at: 4), "E G# {C7}")
        XCTAssertEqual(preview(at: 14), "C# F {C7}")
        song.parts[0].pitchSemitones = 0
        XCTAssertEqual(preview(at: 4), "D# G {C7}")
        XCTAssertEqual(preview(at: 14), "C# F {C7}")
    }

    func testColoredWordsKeepUnicodeThroughSerialization() throws {
        let source = [ItemTextColors.Run(text: "É 🎵 "), .init(text: "Am7\nRé", color: 0xff4040), .init(text: " <script> literal")]
        let encoded = ItemTextColors.encode(source)
        XCTAssertEqual(ItemTextColors.runs(encoded), source)
        XCTAssertEqual(ItemTextColors.plain(encoded), "É 🎵 Am7\nRé <script> literal")
        let saved = try JSONEncoder().encode(encoded)
        XCTAssertEqual(ItemTextColors.runs(try JSONDecoder().decode(String.self, from: saved)), source)
        XCTAssertEqual(ItemTextColors.encode([.init(text: "Am\nG")]), "Am\nG")
    }
    func testColumnsPreserveIndependentColorsAndEmptySecondColumn() throws {
        let first = ItemTextColors.encode([.init(text: "Primeira 🎵", color: 0xff4040)])
        let second = ItemTextColors.encode([.init(text: "Segunda\nRé", color: 0x54ef86)])
        let value = ItemTextColors.encodeColumns([first, second])
        XCTAssertEqual(ItemTextColors.columns(value), [first, second])
        XCTAssertEqual(ItemTextColors.plain(value), "Primeira 🎵\nSegunda\nRé")
        XCTAssertEqual(ItemTextColors.columns(ItemTextColors.encodeColumns([first, ""])), [first, ""])
        let saved = try JSONEncoder().encode(value)
        XCTAssertEqual(ItemTextColors.columns(try JSONDecoder().decode(String.self, from: saved)), [first, second])
        XCTAssertEqual(ItemTextColors.columns("Legacy text"), ["Legacy text"])
        let malformed = ItemTextColors.columnsPrefix + "[1,2]"
        XCTAssertEqual(ItemTextColors.columns(malformed), [malformed])
        let nested = ItemTextColors.encodeColumns([value, ""])
        XCTAssertEqual(ItemTextColors.columns(nested), [nested])
    }
    func testMalformedFormattingStaysLiteralAndColorsMerge() {
        for invalid in ["not json", "[{\"text\":\"Am\",\"color\":16777216}]", "[{\"text\":\"Am\",\"color\":-1}]"] {
            let text = ItemTextColors.prefix + invalid
            XCTAssertEqual(ItemTextColors.plain(text), text)
        }
        XCTAssertEqual(ItemTextColors.runs(ItemTextColors.encode([.init(text: "A", color: 0x54ef86), .init(text: "m", color: 0x54ef86)])), [.init(text: "Am", color: 0x54ef86)])
    }
}
