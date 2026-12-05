import XCTest
@testable import JarasApplication

final class TeleprompterSettingsTests: XCTestCase {
    func testLyricModeIsIndependentForEachPanelAndPreset() throws {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = TeleprompterSettingsStore(defaults: defaults, key: "tp1")
        let second = TeleprompterSettingsStore(defaults: defaults, key: "tp2")
        var profile = first.current
        XCTAssertEqual(profile.lyricMode, "page")
        let old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
        XCTAssertNil(old["lyricsDisplayMode"])
        XCTAssertEqual(try JSONDecoder().decode(TeleprompterSettings.self, from: JSONSerialization.data(withJSONObject: old)).lyricMode, "page")
        profile.lyricMode = "verticalScroll"
        first.select(.night)
        first.update(profile)
        first.select(.day)
        XCTAssertEqual(first.current.lyricMode, "page")
        second.select(.night)
        XCTAssertEqual(second.current.lyricMode, "page")
        second.select(.day)
        second.update(profile)
        let reopened = TeleprompterSettingsStore(defaults: defaults, key: "tp1")
        reopened.select(.night)
        XCTAssertEqual(reopened.current.lyricMode, "verticalScroll")
        profile.lyricsDisplayMode = "unknown"
        XCTAssertEqual(profile.lyricMode, "page")
    }

    func testVerticalLyricsFollowCursorAcrossConsecutiveCuesAndPause() {
        var cue = TeleprompterLyricScroll(id: UUID(), duration: 10, elapsed: 0, playing: true)
        XCTAssertEqual(cue.offset(), 0)
        cue.elapsed = 5
        XCTAssertEqual(cue.offset(), -0.08, accuracy: 1e-9)
        cue.elapsed = 10
        let last = cue.offset()
        for duration in [6.0, 0.2, 14.0] {
            cue = .init(id: UUID(), duration: duration, elapsed: 0, playing: true, previousText: "Letra anterior")
            XCTAssertEqual(cue.offset() - 1, last, accuracy: 1e-9)
            cue.elapsed = cue.entryDuration
            XCTAssertLessThan(cue.offset(), 0)
            cue.elapsed = duration / 2
            cue.playing = false
            XCTAssertEqual(cue.offset(advancingBy: 5), -0.08, accuracy: 1e-9)
            cue.elapsed = duration
            XCTAssertEqual(cue.offset(), last, accuracy: 1e-9)
        }
    }

    func testPreviewPreferencesRetainIndependentScalesAndColorSources() throws {
        let legacy = TeleprompterSettings()
        let decoded = try JSONDecoder().decode(TeleprompterSettings.self, from: JSONEncoder().encode(legacy))
        XCTAssertEqual(decoded.previewColorMode, "region")
        XCTAssertEqual(decoded.previewBlockNameScale, 100)
        XCTAssertEqual(decoded.previewRegionTimeScale, 100)
        XCTAssertEqual(decoded.previewBlockTimeScale, 100)
        XCTAssertFalse(decoded.showsLyricsWithPreview)

        var preview = decoded
        preview.previewColorMode = "setlist"
        XCTAssertEqual(preview.previewNameColor(region: 0x112233, setlist: 0x445566), 0x445566)
        preview.previewColorMode = "user"
        preview.previewUserColor = 0x778899
        preview.previewScale = 125
        preview.previewBlockNameScale = 110
        preview.previewRegionTimeScale = 70
        preview.previewBlockTimeScale = 55
        preview.showsLyricsWithPreview = true
        let restored = try JSONDecoder().decode(TeleprompterSettings.self, from: JSONEncoder().encode(preview))
        XCTAssertEqual(restored, preview)
        XCTAssertEqual(restored.previewNameColor(region: 0x112233, setlist: 0x445566), 0x778899)
    }

    func testPreviewSlotsAdvanceIndependentlyAndPersist() {
        let (defaults, suite) = preferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        var slots = TeleprompterPreviewSlots.load(defaults: defaults)
        XCTAssertEqual(slots.label(0), "1–4")
        for expected in ["1", "2", "1–2", "2", "3", "2–3", "3", "4", "3–4", "4", "1–4"] {
            slots.advance(0)
            XCTAssertEqual(slots.label(0), expected)
        }
        XCTAssertEqual(slots.visibleBlocks, 0..<4)
        XCTAssertEqual(slots.label(1), "5–8")
        for expected in ["5", "6", "5–6", "6", "7", "6–7", "7", "8", "7–8", "8", "5–8"] {
            slots.advance(1)
            XCTAssertEqual(slots.label(1), expected)
        }
        XCTAssertEqual(slots.visibleBlocks, 4..<8)
        slots.save(defaults: defaults)
        XCTAssertEqual(TeleprompterPreviewSlots.load(defaults: defaults), slots)
    }

    func testIgnorePreviewPersistsIndependentlyAndOlderSettingsDefaultToFalse() throws {
        let (defaults,suite) = preferences(); defer { defaults.removePersistentDomain(forName: suite) }
        let first = TeleprompterSettingsStore(defaults: defaults)
        let second = TeleprompterSettingsStore(defaults: defaults, key: "tp2")
        var settings = first.current; settings.ignoresPreview = true; first.update(settings)
        XCTAssertFalse(first.current.displaysPreview(true))
        XCTAssertTrue(second.current.displaysPreview(true))
        XCTAssertFalse(second.current.displaysPreview(false))
        XCTAssertTrue(TeleprompterSettingsStore(defaults: defaults).current.ignoresPreview)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        legacy.removeValue(forKey: "ignorePreview")
        let decoded = try JSONDecoder().decode(TeleprompterSettings.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertFalse(decoded.ignoresPreview)
        XCTAssertTrue(decoded.displaysPreview(true))
    }
    func testLegacySettingsDecodeWithoutStretchAndNewStretchPersists() throws {
        var settings = TeleprompterSettings()
        let legacy = try JSONEncoder().encode(settings)
        XCTAssertFalse(try JSONDecoder().decode(TeleprompterSettings.self, from: legacy).stretchesMedia)
        settings.stretchesMedia = true
        XCTAssertTrue(try JSONDecoder().decode(TeleprompterSettings.self, from: JSONEncoder().encode(settings)).stretchesMedia)
    }
    private func preferences() -> (UserDefaults, String) {
        let suite = "jaras-teleprompter-test-" + UUID().uuidString
        return (UserDefaults(suiteName: suite)!, suite)
    }
    func testNightAndDayRetainIndependentEditsAcrossReopening() {
        let (defaults,suite) = preferences(); defer { defaults.removePersistentDomain(forName: suite) }
        let store = TeleprompterSettingsStore(defaults: defaults)
        XCTAssertEqual(store.selected,.night)
        var night = store.current; night.textColor = 0x123456; night.clockPosition = "left-bottom"; night.textScale = 70; night.stretchesMedia = true
        XCTAssertTrue(store.update(night))
        XCTAssertTrue(store.select(.day))
        XCTAssertEqual(store.current.textColor,0xffffff)
        var day = store.current; day.textColor = 0x654321; day.clockPosition = "right-top"; day.chordScale = 15
        XCTAssertTrue(store.update(day))
        let reopened = TeleprompterSettingsStore(defaults: defaults)
        XCTAssertEqual(reopened.selected,.day)
        XCTAssertEqual(reopened.current,day)
        reopened.select(.night)
        XCTAssertEqual(reopened.current,night)
    }
    func testTwoTelepromptersKeepSeparatePresetsAndChordVisibility() {
        let (defaults, suite) = preferences(); defer { defaults.removePersistentDomain(forName: suite) }
        let first = TeleprompterSettingsStore(defaults: defaults)
        let second = TeleprompterSettingsStore(defaults: defaults, key: "jaras.teleprompter2.settings")
        var firstNight = first.current; firstNight.chordsEnabled = false
        XCTAssertTrue(first.update(firstNight))
        XCTAssertTrue(second.select(.day))
        var secondDay = second.current; secondDay.chordsEnabled = true; secondDay.textColor = 0x123456
        XCTAssertTrue(second.update(secondDay))
        XCTAssertFalse(TeleprompterSettingsStore(defaults: defaults).current.chordsEnabled)
        let reopenedSecond = TeleprompterSettingsStore(defaults: defaults, key: "jaras.teleprompter2.settings")
        XCTAssertEqual(reopenedSecond.selected, .day)
        XCTAssertEqual(reopenedSecond.current, secondDay)
    }
    func testSanitizationProtectsSliderRangesAndDisplayChoices() {
        var value = TeleprompterSettings()
        value.chordScale = 170; value.textScale = .nan; value.clockScale = 600; value.songNameScale = 0
        value.mediaScale = .infinity; value.previewScale = -50; value.clockPosition = "invalid"; value.fontFamily = "missing"
        value.borderColor = 0xff123456
        let result = value.sanitized()
        XCTAssertEqual(result.chordScale,100)
        XCTAssertEqual(result.textScale,100)
        XCTAssertEqual(result.clockScale,150)
        XCTAssertEqual(result.songNameScale,35)
        XCTAssertEqual(result.mediaScale,100)
        XCTAssertEqual(result.previewScale,35)
        XCTAssertEqual(result.clockPosition,"center-top")
        XCTAssertEqual(result.fontFamily,"system")
        XCTAssertEqual(result.borderColor,0x123456)
    }
    func testOpeningAndSelectingCurrentPresetDoNotWritePreferences() {
        let (defaults,suite) = preferences(); defer { defaults.removePersistentDomain(forName: suite) }
        let store = TeleprompterSettingsStore(defaults: defaults)
        XCTAssertNil(defaults.data(forKey: TeleprompterSettingsStore.preferenceKey))
        XCTAssertFalse(store.select(.night))
        XCTAssertFalse(store.update(store.current))
        XCTAssertNil(defaults.data(forKey: TeleprompterSettingsStore.preferenceKey))
        XCTAssertEqual(store.current.chordScale,50)
        XCTAssertEqual(store.current.clockExpiredColor,0xff3131)
        XCTAssertTrue(store.current.clockEnabled && store.current.localClockEnabled)
        XCTAssertEqual(store.current.display("Olá Café"),"OLÁ CAFÉ")
    }
    func testInvalidSavedDataRecoversWithoutOverwritingItOnOpen() {
        let (defaults,suite) = preferences(); defer { defaults.removePersistentDomain(forName: suite) }
        let broken = Data("incomplete settings".utf8)
        defaults.set(broken,forKey: TeleprompterSettingsStore.preferenceKey)
        let store = TeleprompterSettingsStore(defaults: defaults)
        XCTAssertEqual(store.current,TeleprompterSettings())
        XCTAssertEqual(defaults.data(forKey: TeleprompterSettingsStore.preferenceKey),broken)
        store.select(.day)
        XCTAssertEqual(TeleprompterSettingsStore(defaults: defaults).current,TeleprompterSettings(preset: .day))
    }
}
