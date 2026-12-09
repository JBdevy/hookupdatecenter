#pragma once
#include <functional>
#include <map>
#include "Localization.h"
#include "Session.h"
#include "MIDIEditing.h"
#include "MIDIPlayback.h"
#include "TimelineGrid.h"
#include "Appearance.h"
#include "EditorShortcuts.h"
#include "ClickProgram.h"
#include "LibraryMIDIChords.h"
namespace catlive {
inline void drawPianoNoteLabel(Graphics& g, juce::Rectangle<float> bounds, int pitch, int velocity) {
    if (bounds.getWidth() <= 14 || bounds.getHeight() < 11) return;
    static constexpr const char* names[]{"C","C#","D","D#","E","F","F#","G","G#","A","A#","B"};
    static std::map<int,std::pair<String,float>> labels;
    const int key = pitch * 128 + velocity;
    auto at = labels.find(key);
    const auto font = theme::font(10);
    if (at == labels.end()) {
        const String text = String(names[jlimit(0,127,pitch) % 12]) + String(pitch / 12 - 1) + " - " + String(velocity);
        at = labels.emplace(key,std::make_pair(text,std::ceil(GlyphArrangement::getStringWidth(font,text)))).first;
    }
    if (bounds.getWidth() < at->second.second + 6) return;
    Graphics::ScopedSaveState save(g);
    g.setColour(Colours::black);
    g.setFont(font);
    g.drawText(at->second.first,bounds.reduced(3,0),Justification::centredLeft,false);
}
// Piano keyboard drawn like a real one, matching the Mac and iPad editors:
// white keys share each octave in real proportions (C–E over five rows,
// F–B over seven) and the shorter black keys sit on top of their note rows.
namespace pianoKeys {
inline bool black(int pitch) {
    const int key = pitch % 12;
    return key == 1 || key == 3 || key == 6 || key == 8 || key == 10;
}
constexpr float blackDepth = .62f;
struct Key { int pitch; juce::Rectangle<float> rect; };
template <class RowTop>
inline void layout(int low, int high, float h, float x, float width, RowTop rowTop,
                   std::vector<Key> &white, std::vector<Key> &blackKeys) {
    for (int pitch = std::max(0, low - 2); pitch <= std::min(127, high + 2); ++pitch) {
        if (black(pitch)) {
            blackKeys.push_back({pitch, {x, rowTop(pitch), width * blackDepth, h}});
            continue;
        }
        const int tone = pitch % 12;
        const float cBottom = rowTop(pitch - tone) + h;
        const float size = tone <= 4 ? 5 * h / 3 : 7 * h / 4;
        const float bottom = tone <= 4 ? cBottom - float(tone / 2) * size
                                       : cBottom - 5 * h - float((tone - 5) / 2) * size;
        white.push_back({pitch, {x, bottom - size, width, size}});
    }
}
inline bool showsLabels(float h) { return 12 * h >= 14; }
template <class RowTop>
inline void draw(Graphics &g, int low, int high, float h, float x, float width, RowTop rowTop,
                 const std::set<int> &lit, float fontSize) {
    std::vector<Key> white, blackKeys;
    layout(low, high, h, x, width, rowTop, white, blackKeys);
    const float separator = std::min(1.f, std::max(.5f, h / 4));
    for (const auto &key : white) {
        g.setColour(lit.count(key.pitch) ? theme::green : Colour(0xffd1d1d1));
        g.fillRect(key.rect);
        g.setColour(Colour(0xff595959));
        g.fillRect(key.rect.withHeight(separator));
    }
    const float radius = std::min(2.f, h / 4);
    for (const auto &key : blackKeys) {
        g.setColour(lit.count(key.pitch) ? theme::green.darker(.4f) : Colour(0xff141414));
        g.fillRoundedRectangle(key.rect, radius);
    }
    if (!showsLabels(h)) return;
    g.setColour(Colours::black);
    g.setFont(theme::font(h >= 5 ? fontSize : 7.f, true));
    for (const auto &key : white)
        if (key.pitch % 12 == 0)
            g.drawText("C" + String(key.pitch / 12 - 1), key.rect.withTrimmedRight(3).withSizeKeepingCentre(key.rect.getWidth() - 3, 14.f),
                       Justification::centredRight, false);
}
// Past the black keys' depth a row belongs to the neighbouring white key.
template <class RowTop>
inline int pitchAt(juce::Point<float> point, int row, float h, float x, float width, RowTop rowTop) {
    if (!black(row) || point.x - x < width * blackDepth) return row;
    std::vector<Key> white, blackKeys;
    layout(std::max(0, row - 1), std::min(127, row + 1), h, x, width, rowTop, white, blackKeys);
    for (const auto &key : white)
        if (key.pitch != row && key.rect.getY() <= point.y && point.y < key.rect.getBottom()) return key.pitch;
    return row;
}
// The thinnest note height still shows the 88 piano keys in the key area.
inline double fitMinimum(double keyArea) { return std::min(10., std::max(2., keyArea / 88.)); }
// Once 88 rows are visible, A0–C8 stays on screen.
inline double topRow(double top, double visible) {
    if (visible >= 88 - .01) top = std::max(std::min(top, double(127 - 108)), double(127 - 21 + 1) - visible);
    return jlimit(0., std::max(0., 128 - visible), top);
}
inline float noteInset(double h) { return h >= 6 ? 1.f : 0.f; }
inline Colour noteColour(std::uint32_t key) { return Colour::fromHSV(float(key % 360) / 360.f, .62f, .92f, 1.f); }
/// Each pitch keeps one colour, as on macOS: every G3 has the same colour. The golden
/// angle (137 degrees) keeps neighbouring pitches apart on the colour wheel.
inline std::uint32_t pitchColourKey(int pitch) { return std::uint32_t(std::max(0, pitch) * 137); }
inline String noteName(int pitch) {
    static constexpr const char *names[]{"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"};
    return String(names[jlimit(0, 127, pitch) % 12]) + String(pitch / 12 - 1);
}
} // namespace pianoKeys
// One bar of the score, engraved from MIDI notes like MIDIScoreBar on macOS: durations
// quantised to sixteenths, chords that start together share a stem, long values become
// tied pieces, gaps become rests and accidentals follow C major spelling (C#, Eb, F#, G#, Bb).
struct MIDIScoreBar {
    struct Note { int step; int shown; bool show; };
    struct Piece {
        int start = 0, length = 16;
        std::vector<Note> notes;
        bool tieIn = false, tieOut = false, wholeBar = false;
        bool rest() const { return notes.empty(); }
        double meanStep() const {
            if (notes.empty()) return 4;
            double sum = 0; for (const auto& note : notes) sum += note.step;
            return sum / double(notes.size());
        }
        std::vector<float> headOffsets(bool up) const {
            std::vector<float> offsets(notes.size(), 0.f);
            if (up) {
                for (size_t i = 1; i < notes.size(); ++i)
                    if (notes[i].step - notes[i - 1].step == 1 && offsets[i - 1] == 0) offsets[i] = 1;
            } else {
                for (size_t i = notes.size(); i-- > 1;)
                    if (notes[i].step - notes[i - 1].step == 1 && offsets[i] == 0) offsets[i - 1] = -1;
            }
            return offsets;
        }
        int accidentalColumn(size_t index) const {
            int count = 0; for (size_t i = 0; i < index; ++i) count += notes[i].show ? 1 : 0;
            return count % 2;
        }
    };
    struct Stem { float x = 0, from = 0, to = 0; bool up = true; int flags = 0; };
    struct Beam { float x1, y1, x2, y2; bool up; };

    static constexpr int degree[]{0,0,1,2,2,3,3,4,4,5,6,6};
    static constexpr int accidental[]{0,1,0,-1,0,0,1,0,1,0,-1,0};
    static int step(int pitch) { return pitch / 12 * 7 + degree[pitch % 12] - 37; }
    static std::vector<int> split(int length) {
        static constexpr int values[]{16, 12, 8, 6, 4, 3, 2, 1};
        std::vector<int> result;
        while (length > 0) for (int value : values) if (value <= length) { result.push_back(value); length -= value; break; }
        return result;
    }

    std::vector<Piece> pieces;
    std::vector<std::vector<size_t>> beamGroups;
    int length = 16, lowStep = 0, highStep = 8;

    MIDIScoreBar() = default;
    MIDIScoreBar(const std::vector<PlaybackNote>& notes, double start, double duration, double quarter) {
        const double sixteenth = quarter / 4, end = start + duration;
        length = std::max(1, int(std::lround(duration / sixteenth)));
        struct Group { std::set<int> pitches; bool tieIn = false, tieOut = false; };
        std::map<int, Group> groups;
        for (const auto& note : notes) {
            const double s = std::max(note.start, start), e = std::min(note.end, end);
            const bool continues = note.start < start - 1e-9;
            if (continues && e - s < sixteenth / 2) continue;
            const int first = std::min(length - 1, std::max(0, int(std::lround((s - start) / sixteenth))));
            const int last = std::min(length, std::max(first + 1, int(std::lround((e - start) / sixteenth))));
            auto& group = groups[first * 1024 + last];
            group.pitches.insert(note.pitch);
            group.tieIn = group.tieIn || continues;
            group.tieOut = group.tieOut || note.end - end >= sixteenth / 2;
        }
        if (groups.empty()) { Piece whole; whole.length = length; whole.wholeBar = true; pieces.push_back(whole); return; }
        int cursor = 0;
        std::map<int, int> shownAccidentals;
        const auto rests = [&](int target) {
            for (int value : split(target - cursor)) { Piece rest; rest.start = cursor; rest.length = value; pieces.push_back(rest); cursor += value; }
        };
        for (const auto& [key, group] : groups) {
            const int first = key / 1024, last = key % 1024;
            if (first > cursor) rests(first);
            int position = first;
            const auto parts = split(last - first);
            for (size_t index = 0; index < parts.size(); ++index) {
                Piece piece;
                piece.start = position; piece.length = parts[index];
                piece.tieIn = index > 0 || group.tieIn;
                piece.tieOut = index + 1 < parts.size() || group.tieOut;
                for (int pitch : group.pitches) {
                    const int noteStep = step(pitch), value = accidental[pitch % 12];
                    Note note{noteStep, value, false};
                    const auto known = shownAccidentals.find(noteStep);
                    if ((known == shownAccidentals.end() ? 0 : known->second) != value) {
                        note.show = !piece.tieIn;
                        shownAccidentals[noteStep] = value;
                    }
                    piece.notes.push_back(note);
                }
                lowStep = std::min(lowStep, piece.notes.front().step);
                highStep = std::max(highStep, piece.notes.back().step);
                pieces.push_back(std::move(piece));
                position += parts[index];
            }
            cursor = std::max(cursor, last);
        }
        if (cursor < length) rests(length);
        // Eighths and sixteenths inside one beat are beamed together.
        std::vector<size_t> run;
        const auto flush = [&] { if (run.size() > 1) beamGroups.push_back(run); run.clear(); };
        for (size_t index = 0; index < pieces.size(); ++index) {
            const auto& piece = pieces[index];
            const bool beamable = !piece.rest() && piece.length <= 3 && piece.start / 4 == (piece.start + piece.length - 1) / 4;
            if (beamable && !run.empty() && pieces[run.back()].start + pieces[run.back()].length == piece.start
                && pieces[run.back()].start / 4 == piece.start / 4) {
                run.push_back(index);
            } else {
                flush();
                if (beamable) run.push_back(index);
            }
        }
        flush();
    }

    static bool sameSteps(const Piece& a, const Piece& b) {
        if (a.notes.size() != b.notes.size()) return false;
        for (size_t i = 0; i < a.notes.size(); ++i) if (a.notes[i].step != b.notes[i].step) return false;
        return true;
    }
    int tieTarget(size_t index) const {
        for (size_t other = index + 1; other < pieces.size(); ++other)
            if (pieces[other].start == pieces[index].start + pieces[index].length && pieces[other].tieIn && sameSteps(pieces[other], pieces[index]))
                return pieces[other].start;
        return -1;
    }
    bool hasTieSource(size_t index) const {
        for (size_t other = 0; other < index; ++other)
            if (pieces[other].start + pieces[other].length == pieces[index].start && pieces[other].tieOut && sameSteps(pieces[other], pieces[index]))
                return true;
        return false;
    }

    /// Stems of every note shorter than a whole; beamed runs share a direction and end on
    /// one sloped beam that clears every stem by at least 2.5 spaces.
    std::map<size_t, Stem> stems(const std::function<float(int)>& x, const std::function<float(int)>& y, float head, float gap) const {
        std::map<size_t, Stem> result;
        const auto stem = [&](size_t index, bool up) {
            const auto& piece = pieces[index];
            const float px = x(piece.start), low = y(piece.notes.front().step), high = y(piece.notes.back().step);
            Stem s;
            s.x = up ? px + head / 2 - .6f : px - head / 2 + .6f;
            s.from = up ? low : high; s.to = up ? high - 3.5f * gap : low + 3.5f * gap; s.up = up;
            s.flags = piece.length == 1 ? 2 : piece.length <= 3 ? 1 : 0;
            return s;
        };
        std::set<size_t> beamed;
        for (const auto& group : beamGroups) beamed.insert(group.begin(), group.end());
        for (size_t index = 0; index < pieces.size(); ++index)
            if (!pieces[index].rest() && pieces[index].length < 16 && !beamed.count(index))
                result[index] = stem(index, pieces[index].meanStep() < 4);
        for (const auto& group : beamGroups) {
            double sum = 0; int count = 0;
            for (auto index : group) for (const auto& note : pieces[index].notes) { sum += note.step; ++count; }
            const bool up = sum / std::max(1, count) < 4;
            std::vector<Stem> run;
            for (auto index : group) run.push_back(stem(index, up));
            const auto first = run.front(), last = run.back();
            const float slope = jlimit(-gap, gap, last.to - first.to) / std::max(1.f, last.x - first.x);
            float offset = up ? std::numeric_limits<float>::max() : std::numeric_limits<float>::lowest();
            for (const auto& s : run) {
                const float line = first.to + slope * (s.x - first.x);
                const float needed = up ? std::min(s.to, s.from - 2.5f * gap) - line : std::max(s.to, s.from + 2.5f * gap) - line;
                offset = up ? std::min(offset, needed) : std::max(offset, needed);
            }
            for (size_t i = 0; i < run.size(); ++i) {
                run[i].to = first.to + offset + slope * (run[i].x - first.x);
                run[i].flags = 0;
                result[group[i]] = run[i];
            }
        }
        return result;
    }

    std::vector<Beam> beams(const std::map<size_t, Stem>& stems, float gap) const {
        std::vector<Beam> result;
        for (const auto& group : beamGroups) {
            const auto a = stems.find(group.front()), b = stems.find(group.back());
            if (a == stems.end() || b == stems.end()) continue;
            const auto first = a->second, last = b->second;
            const float slope = (last.to - first.to) / std::max(1.f, last.x - first.x);
            const auto beamY = [&](float x) { return first.to + slope * (x - first.x) + (first.up ? 1.f : -1.f) * .8f * gap; };
            result.push_back({first.x, first.to, last.x, last.to, first.up});
            // Second beam between sixteenths, or a short stub for a lone one.
            for (size_t position = 0; position < group.size(); ++position) {
                const auto index = group[position];
                if (pieces[index].length != 1) continue;
                const auto s = stems.at(index);
                const bool nextSixteenth = position + 1 < group.size() && pieces[group[position + 1]].length == 1;
                const bool previousSixteenth = position > 0 && pieces[group[position - 1]].length == 1;
                if (nextSixteenth) {
                    const auto n = stems.at(group[position + 1]);
                    result.push_back({s.x, beamY(s.x), n.x, beamY(n.x), s.up});
                } else if (!previousSixteenth) {
                    const float x2 = position + 1 < group.size() ? s.x + gap : s.x - gap;
                    result.push_back({std::min(s.x, x2), beamY(std::min(s.x, x2)), std::max(s.x, x2), beamY(std::max(s.x, x2)), s.up});
                }
            }
        }
        return result;
    }
};

// Sheet music like the macOS panel: black ink on paper sheets, bars at 7 staff spaces per quarter note.
class MIDIStaffCanvas final : public Component {
public:
    static constexpr float gap = 12.f, half = gap / 2, clefWidth = 74.f;
    static inline const Colour paper{0xfffffef7}, ink = Colours::black;

    void setScore(const jaras::Song* song, const jaras::Track* track, const jaras::AudioClip* clip, int channel) {
        measures.clear();
        if (!song || !track || !clip || clip->duration <= 0) return;
        const double end = clip->startTime + clip->duration;
        const auto sections = timelineGrid::rulerSections(*song, end);
        std::vector<PlaybackNote> notes;
        for (const auto& note : takePlaybackNotes(*track, *clip, *song, true))
            if (channel == 0 || note.channel == channel) notes.push_back(note);
        std::stable_sort(notes.begin(), notes.end(), [](const auto& a, const auto& b) { return a.start < b.start; });
        size_t next = 0;
        int64_t number = 1;
        std::vector<PlaybackNote> carried;
        for (const auto& section : sections) {
            const double bar = section.barSeconds();
            const auto count = std::max<int64_t>(1, int64_t(std::ceil((section.end - section.start) / bar - 1e-9)));
            const auto first = std::max<int64_t>(0, int64_t(std::floor((clip->startTime - section.start) / bar)));
            for (auto index = first; index < count; ++index) {
                const auto start = section.start + index * bar, limit = std::min(section.end, start + bar);
                if (start >= end || limit <= clip->startTime) continue;
                Measure measure{number + index, section.beats, section.unit, start, limit, 60. / section.bpm, {}, false, 0};
                // Notes still sounding from the previous bar continue here, tied.
                std::vector<PlaybackNote> barNotes;
                for (const auto& note : carried) if (note.end > start + 1e-9) barNotes.push_back(note);
                while (next < notes.size() && notes[next].start < limit - 1e-9) barNotes.push_back(notes[next++]);
                carried.clear();
                for (const auto& note : barNotes) if (note.end > limit + 1e-9) carried.push_back(note);
                measure.score = MIDIScoreBar(barNotes, start, limit - start, measure.quarter);
                measure.showsMeter = !measures.empty() && (measures.back().beats != section.beats || measures.back().unit != section.unit);
                measures.push_back(std::move(measure));
            }
            number += count;
        }
    }

    // Sheet music like Logic's page view: portrait 9:16 sheets on a grey desk. Systems wrap and
    // justify inside each sheet; the zoom magnifies the sheets, so zooming out shows more of them.
    static constexpr float sheetWidth = 900.f, sheetHeight = 1600.f, sheetMargin = 60.f, sheetSpacing = 24.f;
    static inline const Colour desk{0xffc2c2ba};
    void setZoom(float value) { scale = .6f * jlimit(.24f, 3.6f, value); }

    void fit(int viewportWidth, int viewportHeight) {
        int low = 0, high = 8;
        for (const auto& bar : measures) { low = std::min(low, bar.score.lowStep); high = std::max(high, bar.score.highStep); }
        // Room above and below the staff for ledger notes, stems and beams.
        const float above = std::max(0, high - 8) * half + 4.5f * gap, below = std::max(0, -low) * half + 4.5f * gap;
        band = above + 4 * gap + below;
        top = above;
        systems.clear();
        const float available = sheetWidth - 2 * sheetMargin - clefWidth;
        size_t first = 0;
        float used = 0;
        const auto close = [&](size_t end, bool last) {
            if (first == end) return;
            const float stretch = !last || used > available * .7f ? available / std::max(1.f, used) : 1.f;
            float x = 0;
            for (size_t index = first; index < end; ++index) {
                auto& bar = measures[index];
                bar.width = naturalWidth(bar) * stretch; bar.x = x; bar.row = int(systems.size()); x += bar.width;
            }
            systems.push_back({first, end});
            first = end; used = 0;
        };
        for (size_t index = 0; index < measures.size(); ++index) {
            if (index > first && used + naturalWidth(measures[index]) > available) close(index, false);
            used += naturalWidth(measures[index]);
        }
        close(measures.size(), true);
        perSheet = std::max(1, int((sheetHeight - 2 * sheetMargin) / band));
        sheets = (int(systems.size()) + perSheet - 1) / perSheet;
        const float w = sheetWidth * scale, h = sheetHeight * scale;
        columns = jlimit(1, std::max(1, sheets), int((float(viewportWidth) - sheetSpacing) / (w + sheetSpacing)));
        const float content = float(columns) * (w + sheetSpacing) + sheetSpacing;
        const int width = std::max(viewportWidth, int(std::ceil(content)));
        left = (float(width) - content) / 2 + sheetSpacing;
        const int sheetRows = std::max(1, (sheets + columns - 1) / columns);
        setSize(width, std::max(viewportHeight, int(std::ceil(float(sheetRows) * (h + sheetSpacing) + sheetSpacing))));
        cursor.reset();
        repaint();
    }

    bool empty() const { return measures.empty(); }
    std::optional<std::pair<int, int>> firstMeter() const {
        if (measures.empty()) return std::nullopt;
        return std::pair<int, int>{measures.front().beats, measures.front().unit};
    }
    struct Cursor { float x; int row; bool operator==(const Cursor& other) const { return x == other.x && row == other.row; } };

    juce::Rectangle<float> sheetBounds(int sheet) const {
        const float w = sheetWidth * scale, h = sheetHeight * scale;
        return {left + float(sheet % columns) * (w + sheetSpacing), sheetSpacing + float(sheet / columns) * (h + sheetSpacing), w, h};
    }
    /// A system's staff band on the canvas, from the clef to the right margin.
    juce::Rectangle<float> systemBounds(int row) const {
        const auto sheet = sheetBounds(row / perSheet);
        return {sheet.getX() + sheetMargin * scale, sheet.getY() + (sheetMargin + float(row % perSheet) * band) * scale,
                (sheetWidth - 2 * sheetMargin) * scale, band * scale};
    }
    std::optional<juce::Rectangle<int>> cursorSheet() const {
        if (!cursor) return std::nullopt;
        return sheetBounds(cursor->row / perSheet).getSmallestIntegerContainer();
    }

    /// Timeline seconds to the bar position: x from the system's first bar, in sheet units.
    std::optional<Cursor> xAt(double time) const {
        for (const auto& bar : measures)
            if (time >= bar.start - 1e-9 && time < bar.end + 1e-9) {
                const auto [left, width] = noteSpan(bar, bar.width);
                const double position = (time - bar.start) / (bar.quarter / 4) / double(bar.score.length);
                return Cursor{bar.x + left + float(jlimit(0., 1., position)) * width, bar.row};
            }
        return std::nullopt;
    }
    /// The nearest sixteenth under x in a system, like the grid ruler.
    std::optional<double> snappedTimeAt(float x, int row) const {
        const Measure* found = nullptr;
        for (const auto& bar : measures) {
            if (bar.row != row) continue;
            if (!found || bar.x <= x) found = &bar;
        }
        if (!found) return std::nullopt;
        const auto [left, width] = noteSpan(*found, found->width);
        const double position = jlimit(0., 1., double((x - found->x - left) / width));
        const double sixteenth = found->quarter / 4;
        return std::min(found->end, found->start + std::round(position * double(found->score.length)) * sixteenth);
    }
    std::function<void(double)> seek;
    void mouseUp(const MouseEvent& e) override {
        if (!seek || e.mouseWasDraggedSinceMouseDown() || measures.empty()) return;
        for (int sheet = 0; sheet < sheets; ++sheet) {
            const auto bounds = sheetBounds(sheet);
            if (!bounds.contains(e.position)) continue;
            const float x = (e.position.x - bounds.getX()) / scale - sheetMargin - clefWidth;
            const int local = int(std::floor(((e.position.y - bounds.getY()) / scale - sheetMargin) / band));
            const int row = sheet * perSheet + local;
            if (x < 0 || local < 0 || local >= perSheet || row >= int(systems.size())) return;
            if (const auto time = snappedTimeAt(x, row)) seek(*time);
            return;
        }
    }
    void setCursor(double time) {
        const auto next = xAt(time);
        if (next == cursor) return;
        const auto mark = [this](const std::optional<Cursor>& at) { if (at) repaint(cursorLine(*at).expanded(2, 0).getSmallestIntegerContainer()); };
        mark(cursor); cursor = next; mark(cursor);
    }

    /// Clef, and the first time signature, at the head of each system, as in Logic.
    static void drawHeader(Graphics& g, float width, float top, std::optional<std::pair<int, int>> meter) {
        g.setColour(ink);
        for (int line = 0; line < 5; ++line) g.drawLine(4.f, top + line * gap, width, top + line * gap, 1.f);
        g.drawLine(4.f, top, 4.f, top + 4 * gap, 1.f);
        g.setFont(Font(FontOptions("Segoe UI Symbol", 4.75f * gap, Font::plain)));
        g.drawText(String::charToString(0x1d11e), juce::Rectangle<float>(2.f, top - 1.125f * gap, 4.25f * gap, 6 * gap), Justification::centred);
        if (meter) {
            g.setFont(Font(FontOptions("Times New Roman", 2.7f * gap, Font::bold)));
            drawCentred(g, String(meter->first), 55.f, top + gap, 2 * gap, 2.2f * gap);
            drawCentred(g, String(meter->second), 55.f, top + 3 * gap, 2 * gap, 2.2f * gap);
        }
    }

    void paint(Graphics& g) override {
        g.fillAll(desk);
        if (measures.empty()) {
            g.setColour(Colours::black.withAlpha(.55f)); g.setFont(theme::font(13));
            g.drawText(TRANS("Nenhum item MIDI na pista selecionada"), getLocalBounds().withHeight(80), Justification::centred);
            return;
        }
        const auto clip = g.getClipBounds().toFloat();
        for (int sheet = 0; sheet < sheets; ++sheet) {
            const auto bounds = sheetBounds(sheet);
            if (!bounds.intersects(clip.expanded(6))) continue;
            g.setColour(Colours::black.withAlpha(.18f));
            g.fillRect(bounds.translated(0, 2).expanded(1));
            g.setColour(paper);
            g.fillRect(bounds);
            Graphics::ScopedSaveState sheetState(g);
            g.reduceClipRegion(bounds.getSmallestIntegerContainer());
            g.addTransform(AffineTransform::scale(scale).translated(bounds.getX(), bounds.getY()));
            const int last = std::min(int(systems.size()), (sheet + 1) * perSheet);
            for (int row = sheet * perSheet; row < last; ++row) {
                const float y = sheetMargin + float(row % perSheet) * band;
                {
                    Graphics::ScopedSaveState state(g);
                    g.addTransform(AffineTransform::translation(sheetMargin, y));
                    drawHeader(g, clefWidth, top, row == 0 ? firstMeter() : std::nullopt);
                }
                for (size_t index = systems[size_t(row)].first; index < systems[size_t(row)].second; ++index) {
                    const auto& bar = measures[index];
                    Graphics::ScopedSaveState state(g);
                    g.addTransform(AffineTransform::translation(sheetMargin + clefWidth + bar.x, y));
                    drawBar(g, bar, bar.width, index == systems[size_t(row)].first);
                }
            }
        }
        if (cursor) {
            g.setColour(theme::green);
            g.fillRect(cursorLine(*cursor));
        }
    }

private:
    struct Measure {
        int64_t number;
        int beats, unit;
        double start, end, quarter;
        MIDIScoreBar score;
        bool showsMeter;
        float x;
        float width = 0;
        int row = 0;
    };
    std::vector<Measure> measures;
    std::vector<std::pair<size_t, size_t>> systems;
    float top = 60, band = 120, scale = .6f, left = sheetSpacing;
    int perSheet = 1, sheets = 0, columns = 1;
    std::optional<Cursor> cursor;

    juce::Rectangle<float> cursorLine(const Cursor& at) const {
        const auto system = systemBounds(at.row);
        return {system.getX() + (clefWidth + at.x) * scale - .75f, system.getY(), 1.5f, system.getHeight()};
    }
    /// 7 staff spaces per quarter, plus room for a meter change.
    float naturalWidth(const Measure& bar) const {
        return float((bar.end - bar.start) / bar.quarter) * 7 * gap + (bar.showsMeter ? 2.4f * gap : 0) + 1.6f * gap;
    }
    /// Where the bar's notes start and how wide they spread, after its time signature.
    static std::pair<float, float> noteSpan(const Measure& bar, float width) {
        const float head = 1.3f * gap, left = .8f * gap + (bar.showsMeter ? 2.4f * gap : 0) + head / 2 + .4f * gap;
        return {left, std::max(1.f, width - left - head / 2 - .8f * gap)};
    }

    static void drawCentred(Graphics& g, const String& text, float cx, float cy, float w, float h) {
        g.drawText(text, juce::Rectangle<float>(cx - w / 2, cy - h / 2, w, h), Justification::centred, false);
    }

    void drawBar(Graphics& g, const Measure& bar, float width, bool numbered) const {
        const float bottom = top + 4 * gap, head = 1.3f * gap, headHeight = .9f * gap;
        g.setColour(ink);
        for (int line = 0; line < 5; ++line) g.drawLine(0, top + line * gap, width, top + line * gap, 1.f);
        g.drawLine(width - .5f, top, width - .5f, bottom, 1.f);
        // Like Logic, the staff numbers every fourth bar (or each system); the ruler numbers them all.
        if (numbered) {
            g.setFont(Font(FontOptions("Times New Roman", 15.f, Font::plain)));
            g.drawText(String((int64)bar.number), juce::Rectangle<float>(3, top - 2.9f * gap, 60, 16), Justification::centredLeft);
        }
        float left = .8f * gap;
        if (bar.showsMeter) {
            g.setFont(Font(FontOptions("Times New Roman", 2.7f * gap, Font::bold)));
            drawCentred(g, String(bar.beats), left + .6f * gap, top + gap, 2 * gap, 2.2f * gap);
            drawCentred(g, String(bar.unit), left + .6f * gap, top + 3 * gap, 2 * gap, 2.2f * gap);
            left += 2.4f * gap;
        }
        const auto& score = bar.score;
        const auto [noteLeft, noteWidth] = noteSpan(bar, width);
        const std::function<float(int)> x = [&](int position) { return noteLeft + float(position) / float(score.length) * noteWidth; };
        const std::function<float(int)> y = [&](int step) { return bottom - float(step) * half; };
        const auto drawHead = [&](float cx, float cy, bool hollow) {
            Path shape; shape.addEllipse(-head / 2, -headHeight / 2, head, headHeight);
            g.setColour(ink);
            g.fillPath(shape, AffineTransform::rotation(-.35f).translated(cx, cy));
            if (hollow) {
                Path hole; hole.addEllipse(-head * .3f, -headHeight * .2f, head * .6f, headHeight * .4f);
                g.setColour(paper);
                g.fillPath(hole, AffineTransform::rotation(-.55f).translated(cx, cy));
                g.setColour(ink);
            }
        };
        for (const auto& piece : score.pieces)
            if (piece.rest()) drawRest(g, piece.wholeBar ? 16 : piece.length, piece.wholeBar ? width / 2 : x(piece.start) + .2f * gap);
        const auto stems = score.stems(x, y, head, gap);
        for (size_t index = 0; index < score.pieces.size(); ++index) {
            const auto& piece = score.pieces[index];
            if (piece.rest()) continue;
            const float px = x(piece.start);
            const auto found = stems.find(index);
            const bool up = found != stems.end() ? found->second.up : piece.meanStep() < 4;
            const auto offsets = piece.headOffsets(up);
            const float rightmost = *std::max_element(offsets.begin(), offsets.end());
            for (size_t n = 0; n < piece.notes.size(); ++n) {
                const auto& note = piece.notes[n];
                const float hx = px + offsets[n] * head, hy = y(note.step);
                for (int ledger = -2; ledger >= note.step; ledger -= 2) g.drawLine(hx - .95f * gap, y(ledger), hx + .95f * gap, y(ledger), 1.f);
                for (int ledger = 10; ledger <= note.step; ledger += 2) g.drawLine(hx - .95f * gap, y(ledger), hx + .95f * gap, y(ledger), 1.f);
                drawHead(hx, hy, piece.length >= 8);
                if (note.show) {
                    const float column = float(piece.accidentalColumn(n));
                    g.setFont(Font(FontOptions("Segoe UI Symbol", 2.1f * gap, Font::plain)));
                    const juce_wchar glyph = note.shown > 0 ? 0x266f : note.shown < 0 ? 0x266d : 0x266e;
                    drawCentred(g, String::charToString(glyph), px - head / 2 - .55f * gap - column * .95f * gap,
                                hy - (note.shown < 0 ? .35f * gap : 0), 1.4f * gap, 3 * gap);
                }
                if (piece.length == 3 || piece.length == 6 || piece.length == 12) {
                    const float dotY = note.step % 2 == 0 ? hy - half : hy;
                    g.fillEllipse(px + head * rightmost + head / 2 + .3f * gap, dotY - .17f * gap, .34f * gap, .34f * gap);
                }
            }
            // Ties, drawn away from the stem, to the next piece of the same notes or the bar line.
            if (piece.tieOut) {
                const int target = score.tieTarget(index);
                const float to = target >= 0 ? x(target) - head * .5f : width;
                for (const auto& note : piece.notes) drawTie(g, px + head * .5f, to, y(note.step), up);
            }
            if (piece.tieIn && !score.hasTieSource(index))
                for (const auto& note : piece.notes) drawTie(g, 0, px - head * .5f, y(note.step), up);
            if (found == stems.end()) continue;
            const auto& stem = found->second;
            g.drawLine(stem.x, stem.from, stem.x, stem.to, 1.2f);
            const float direction = stem.up ? 1.f : -1.f;
            for (int flag = 0; flag < stem.flags; ++flag) {
                const float start = stem.to + direction * float(flag) * .8f * gap;
                Path path;
                path.startNewSubPath(stem.x, start);
                path.quadraticTo(stem.x + 1.3f * gap, start + direction * .9f * gap, stem.x + .9f * gap, start + direction * 2.2f * gap);
                g.strokePath(path, PathStrokeType(.28f * gap));
            }
        }
        for (const auto& beam : score.beams(stems, gap)) {
            const float thickness = (beam.up ? 1.f : -1.f) * .5f * gap;
            Path path;
            path.startNewSubPath(beam.x1, beam.y1); path.lineTo(beam.x2, beam.y2);
            path.lineTo(beam.x2, beam.y2 + thickness); path.lineTo(beam.x1, beam.y1 + thickness); path.closeSubPath();
            g.fillPath(path);
        }
    }

    static void drawTie(Graphics& g, float x1, float x2, float y, bool below) {
        if (x2 <= x1 + 2) return;
        const float direction = below ? 1.f : -1.f, base = y + direction * .55f * gap;
        const float lift = direction * std::min(.9f * gap, .15f * (x2 - x1) + .3f * gap);
        Path path;
        path.startNewSubPath(x1, base);
        path.quadraticTo((x1 + x2) / 2, base + lift * 1.6f, x2, base);
        path.quadraticTo((x1 + x2) / 2, base + lift * 1.25f, x1, base);
        path.closeSubPath();
        g.fillPath(path);
    }

    /// Rest symbols by length in sixteenths (16 is also the whole-bar rest).
    void drawRest(Graphics& g, int length, float x) const {
        const auto dot = [&](float cx, float cy, float r) { g.fillEllipse(cx - r, cy - r, 2 * r, 2 * r); };
        g.setColour(ink);
        if (length == 12 || length == 16) {
            g.fillRect(x - .6f * gap, top + gap, 1.2f * gap, .5f * gap);
            if (length == 12) dot(x + 1.1f * gap, top + 1.5f * gap, .17f * gap);
        } else if (length == 8) {
            g.fillRect(x - .6f * gap, top + 1.5f * gap, 1.2f * gap, .5f * gap);
        } else if (length == 4 || length == 6) {
            Path path;
            path.startNewSubPath(x - .25f * gap, top + .45f * gap);
            path.lineTo(x + .45f * gap, top + 1.3f * gap);
            path.lineTo(x - .25f * gap, top + 2.1f * gap);
            path.lineTo(x + .4f * gap, top + 2.9f * gap);
            path.quadraticTo(x - .55f * gap, top + 2.85f * gap, x - .05f * gap, top + 3.55f * gap);
            g.strokePath(path, PathStrokeType(.3f * gap, PathStrokeType::curved, PathStrokeType::rounded));
            if (length == 6) dot(x + .9f * gap, top + 1.5f * gap, .17f * gap);
        } else {
            // Eighth (2, 3) and sixteenth (1) rests: a slanted stem with one or two hooks.
            const int hooks = length == 1 ? 2 : 1;
            g.drawLine(x + .45f * gap, top + 1.45f * gap, x - .1f * gap, top + (hooks == 2 ? 3.6f : 3.05f) * gap, .16f * gap);
            for (int hook = 0; hook < hooks; ++hook) {
                const float hy = top + (1.6f + hook) * gap, hx = x + .45f * gap - hook * .36f * gap;
                dot(hx - .7f * gap, hy, .24f * gap);
                Path path;
                path.startNewSubPath(hx - .7f * gap, hy + .1f * gap);
                path.quadraticTo(hx - .3f * gap, hy + .3f * gap, hx, hy - .15f * gap);
                g.strokePath(path, PathStrokeType(.14f * gap));
            }
            if (length == 3) dot(x + .95f * gap, top + 1.5f * gap, .17f * gap);
        }
    }
};

class MIDIEditorPanel final : public Component, public DragAndDropTarget, private Timer {
  public:
    MIDIEditorPanel(Session &value, Appearance &style, ID item,
                    std::function<void(String)> failure, bool followGrid = false)
        : followGrid(followGrid), session(value), appearance(style), itemID(std::move(item)), projectID(session.project().id),
          error(std::move(failure)), canvas(*this) {
        for (Component *control : std::initializer_list<Component*>{&editToolsViewport, &heightMemoryButton,
                 &zoomMemoryButton, &noteHeight, &zoom, &channel, &velocity, &midiSnap, &filterLabel, &canvas})
            addAndMakeVisible(control);
        pitchLabel.setText(TRANS("Transpose"), dontSendNotification);
        octaveLabel.setText(TRANS("Octave"), dontSendNotification);
        addAndMakeVisible(pitchLabel);
        addAndMakeVisible(octaveLabel);
        for (auto entry : {std::make_pair(&pitchDown, -1), std::make_pair(&pitchUp, 1),
                           std::make_pair(&octaveDown, -12), std::make_pair(&octaveUp, 12)}) {
            addAndMakeVisible(*entry.first);
            entry.first->setWantsKeyboardFocus(false);
            entry.first->onClick = [this, amount = entry.second] { transposeNotes(amount); };
        }
        editToolsViewport.setViewedComponent(&editTools, false);
        editToolsViewport.setScrollBarsShown(false, true);
        editToolsViewport.setScrollBarThickness(5);
        for (Component *control : std::initializer_list<Component*>{&gridLabel, &division, &mode, &swing,
                 &swingPercent, &quantize, &creationLabel, &creationVelocity})
            editTools.addAndMakeVisible(control);
        if (followGrid) {
            // Changes the project's selected track; the preview follows it.
            editTools.addAndMakeVisible(trackPicker);
            trackPicker.setTitle("Pista do MIDI Preview");
            trackPicker.setComponentID("midi-preview-track");
            trackPicker.setTooltip(trackPicker.getTitle());
            trackPicker.onChange = [this] {
                const int index = trackPicker.getSelectedId() - 1;
                if (index >= 0 && index < (int)pickerTracks.size() && selectTrack) selectTrack(pickerTracks[(size_t)index]);
            };
        }
        gridLabel.setText("Grade", dontSendNotification);
        creationLabel.setText("Create Velocity", dontSendNotification);
        for (auto *label : {&gridLabel, &creationLabel, &swingPercent}) {
            label->setFont(theme::font(13));
            label->setColour(Label::textColourId, theme::secondary);
            label->setInterceptsMouseClicks(false, false);
        }
        for (int d : {1, 2, 4, 8, 16, 32, 64, 128})
            division.addItem(d == 1 ? "1" : "1/" + String(d), d);
        mode.addItemList({"Straight", "Triplet", "Dotted", "Swing"}, 1);
        filterLabel.setText("Filter", dontSendNotification);
        filterLabel.setFont(theme::font(11));
        filterLabel.setColour(Label::textColourId, theme::secondary);
        channel.setTitle("Filter");
        channel.setComponentID("midi-channel-filter");
        channel.addItem("Omni", 1);
        for (int i = 1; i <= 16; ++i)
            channel.addItem(String(i), i + 1);
        channel.setSelectedId(1, dontSendNotification);
        channel.onChange = [this] {
            canvas.filter = channel.getSelectedId() - 1;
            canvas.pruneSelection();
            canvas.repaint();
            repaint();
        };
        configureZoomSlider(zoom, "timelineZoomAxis", "piano-time-zoom-slider", "Piano Roll zoom", 24, 360, 100);
        configureZoomSlider(noteHeight, "trackHeightAxis", "piano-note-height-slider", "Note height", 2, 42, 18);
        zoom.setSkewFactorFromMidPoint(std::sqrt(zoom.getMinimum() * zoom.getMaximum()));
        configureZoomMemory(zoomMemoryButton, zoom, zoomMemory, "fitTime", "piano-time-zoom-memory", "Toggle Piano Roll zoom");
        configureZoomMemory(heightMemoryButton, noteHeight, heightMemory, "fitTracks", "piano-note-height-memory", "Toggle note height");
        zoom.onValueChange = [this] {
            if (zoom.getValue() > zoom.getMinimum()) {
                zoomMemory.reset();
                zoomMemoryButton.setToggleState(false, dontSendNotification);
            }
            canvas.scale = zoom.getValue();
            canvas.updateRanges();
        };
        noteHeight.onValueChange = [this] {
            if (noteHeight.getValue() > noteHeight.getMinimum()) {
                heightMemory.reset();
                heightMemoryButton.setToggleState(false, dontSendNotification);
            }
            canvas.setKeyHeight(noteHeight.getValue());
        };
        swing.setRange(0, .95, .01);
        swing.setSliderStyle(Slider::LinearHorizontal);
        swing.setTextBoxStyle(Slider::NoTextBox, false, 0, 0);
        for (auto *selector : {&velocity, &creationVelocity}) {
            selector->setRange(1, 127, 1);
            selector->setValue(100, dontSendNotification);
            selector->setSliderStyle(Slider::IncDecButtons);
            selector->setTextBoxStyle(Slider::TextBoxLeft, false, 34, 22);
        }
        creationVelocity.setTitle("Create Velocity");
        creationVelocity.setTooltip(creationVelocity.getTitle());
        creationVelocity.setComponentID("piano-new-note-velocity");
        velocity.setComponentID("piano-selected-note-velocity");
        midiSnap.setComponentID(followGrid ? "midi-preview-snap" : "piano-roll-snap");
        midiSnap.setTitle("MIDI snapping");
        midiSnap.getProperties().set("icon", "magnet");
        midiSnap.setWantsKeyboardFocus(false);
        midiSnap.setColour(TextButton::buttonColourId, Colour(0xff343434));
        midiSnap.setColour(TextButton::buttonOnColourId, Colour(0xff343434));
        midiSnap.setColour(TextButton::textColourOnId, theme::green);
        midiSnap.setColour(TextButton::textColourOffId, theme::yellow);
        midiSnap.onClick = [this] {
            const auto result = appearance.setMIDISnapEnabled(!appearance.midiSnapEnabled());
            if (result.failed()) error(result.getErrorMessage());
            refreshMIDISnap();
        };
        refreshMIDISnap();
        division.onChange = [this] { changeGrid(); };
        mode.onChange = [this] { changeGrid(); };
        swing.onDragEnd = [this] { changeGrid(); };
        swing.onValueChange = [this] { updateSwingLabel(); };
        velocity.textFromValueFunction = [this](double value) {
            return mixedVelocity && int(value) == velocityReference ? String("-") : String(int(value));
        };
        velocity.valueFromTextFunction = [this](const String& input) -> double {
            const auto digits = input.trim();
            const int value = digits.getIntValue();
            if (!digits.containsOnly("0123456789") || value < 1 || value > 127) return velocity.getValue();
            if (mixedVelocity && value == int(velocity.getValue())) setSelectedVelocity(value);
            return value;
        };
        velocity.onValueChange = [this] { setSelectedVelocity(int(velocity.getValue())); };
        quantize.onClick = [this] { openQuantize(); };
        refresh();
        startTimerHz(20);
    }
    bool isInterestedInDragSource(const SourceDetails& source) override {
        return editable() && str(source.description,"type") == "catlive-midi-chord";
    }
    void itemDropped(const SourceDetails& source) override {
        if (!isInterestedInDragSource(source) || !pianoBounds().contains(source.localPosition)) return;
        const auto* chord = libraryChords::find(str(source.description,"name"));
        if (!chord || !timing || !session.song()) return;
        const auto cursor = session.transport().editPosition;
        if (cursor < clip->startTime || cursor >= clip->startTime + clip->duration) return;
        const auto meter = ClickProgram::meterAt(*session.song(),cursor);
        const auto barSeconds = 60. / meter.bpm * meter.beats * 4. / meter.unit;
        auto next = *clip->midi;
        const auto start = timing->sourceAt(cursor) * next.sourceBPM / 60.;
        const auto length = timing->sourceAt(cursor + barSeconds) * next.sourceBPM / 60. - start;
        std::set<ID> added;
        for (const auto& interval : list(get(*chord,"intervals"))) {
            jaras::MIDINote note{uuid(),start,length,48 + int(interval),int(creationVelocity.getValue()),std::max(1,canvas.filter)};
            added.insert(note.id);
            next.notes.push_back(note);
        }
        if (!added.empty() && commit(next)) {
            canvas.selected = std::move(added);
            canvas.repaint();
        }
    }
    struct PreviewGeometry { double left=0, pixelsPerSecond=1, topPitch=0, height=18; int keys=42, ruler=16; };
    PreviewGeometry previewGeometry;
    bool editsPreview() const { return followGrid && editable(); }
    int previewChannel() const { return channel.getSelectedId() - 1; }
    void drawPreviewNotes(Graphics& g) { canvas.drawNotes(g, canvas.area()); }
    Component& previewInput() { return canvas; }
    MouseCursor previewCursor(juce::Point<float> point) const { return canvas.cursorAt(point); }
    bool hasPreviewNote(juce::Point<float> point) const { return canvas.noteAt(point) != nullptr; }
    juce::Rectangle<int> pianoBounds() const { return canvas.getBounds(); }
    void setPreviewZoom(double value) { zoom.setValue(value,sendNotificationSync); }
    void setPreviewHeight(double value) { noteHeight.setValue(value,sendNotificationSync); }
    double previewZoom() const { return zoom.getValue(); }
    double previewKeyHeight() const { return noteHeight.getValue(); }
    void setPreviewItem(const ID &id) {
        if (id == itemID && projectID == session.project().id) return;
        projectID = session.project().id;
        itemID = id;
        canvas.selected.clear();
        refresh();
    }
    const String& trackTitle() const { return trackName; }
    // Track list for the preview's selector and the track a key press plays on.
    std::function<void(const ID&)> selectTrack;
    void setPreviewTrack(const ID &id) {
        if (previewTrack == id) return;
        previewTrack = id;
        refreshTrackPicker(true);
    }
    // Pitch under the pointer, shown in the toolbar display; -1 clears it.
    void setHoverPitch(int pitch) {
        if (hoverPitch == pitch) return;
        hoverPitch = pitch;
        repaint(hoverBounds);
    }
    // Lights and plays a keyboard key on the track; -1 releases it.
    void pressKey(int pitch) {
        if (pressedKey == pitch) return;
        if (pressedKey >= 0 && !pressedTrack.empty()) session.audio.releaseAuditionNote(pressedKey);
        pressedKey = -1;
        pressedTrack.clear();
        if (pitch >= 0) {
            pressedKey = pitch;
            pressedTrack = followGrid ? previewTrack : trackID;
            if (!pressedTrack.empty())
                session.audio.auditionNote(pressedTrack, pitch, int(creationVelocity.getValue()),
                                           std::max(1, canvas.filter));
            setHoverPitch(pitch);
        }
        canvas.repaint();
    }
    std::set<int> litKeys(std::set<int> playing) const {
        if (pressedKey >= 0) playing.insert(pressedKey);
        return playing;
    }
    // The key area the note-height control fits 88 keys into.
    void setKeyArea(double height) {
        const double minimum = pianoKeys::fitMinimum(height);
        if (std::abs(noteHeight.getMinimum() - minimum) < .01) return;
        noteHeight.setRange(minimum, 42, 0);
        if (noteHeight.getValue() < minimum) noteHeight.setValue(minimum, sendNotificationSync);
    }
    void resized() override {
        const bool compact = followGrid && getHeight() < 170;
        const int top = compact ? 0 : 5;
        const int rightTools = std::max(0, getWidth() - 10 - 189);
        heightMemoryButton.setBounds(rightTools, top, 24, 24);
        zoomMemoryButton.setBounds(rightTools + 24, top, 24, 24);
        noteHeight.setBounds(rightTools + 53, top, 68, 24);
        zoom.setBounds(noteHeight.getRight(), top, 68, 24);
        int x = 0;
        const auto place = [&](Component& control, int width) {
            control.setBounds(x, 0, width, 24);
            x += width + 6;
        };
        if (followGrid) place(trackPicker, 170);
        place(gridLabel, 40);
        place(division, 78);
        place(mode, 104);
        if (mode.getSelectedId() == 4) {
            place(swing, 82);
            place(swingPercent, 38);
        }
        place(quantize, 104);
        place(creationLabel, 100);
        place(creationVelocity, 78);
        editTools.setSize(x - 6, 24);
        editToolsViewport.setBounds(10, top, std::max(0, rightTools - 18), 30);
        // Centred in the free space between the edit tools and the zoom controls.
        const int toolsRight = 10 + std::min(editTools.getWidth(), editToolsViewport.getWidth());
        const int gap = rightTools - 8 - toolsRight;
        hoverBounds = gap >= hoverWidth + 16
            ? juce::Rectangle<int>(toolsRight + (gap - hoverWidth) / 2, top, hoverWidth, 24) : juce::Rectangle<int>();
        const int gridTop = top + editToolsViewport.getHeight() + 3;
        const int footer = (followGrid ? 28 : 38) + (clip && clip->frozenMIDI.value_or(false) ? 22 : 0);
        canvas.setBounds(0, gridTop, getWidth(), std::max(0, getHeight() - gridTop - footer));
        if (!followGrid) setKeyArea(canvas.getHeight() - 36);
        const int y = std::max(0, getHeight() - footer + (followGrid ? 2 : 4));
        velocity.setBounds(getWidth() - 172, y, 78, 24);
        const int left = velocity.getX() - 57;
        octaveUp.setBounds(left - 35, y, 32, 24);
        octaveDown.setBounds(left - 70, y, 32, 24);
        octaveLabel.setBounds(left - 122, y, 50, 24);
        pitchUp.setBounds(left - 148, y, 24, 24);
        pitchDown.setBounds(left - 175, y, 24, 24);
        pitchLabel.setBounds(left - 250, y, 74, 24);
        midiSnap.setBounds(left - 280, y, 24, 24);
        // Wide enough for "Omni" next to the drop-down arrow.
        channel.setBounds(midiSnap.getX() - 92, y, 84, 24);
        filterLabel.setBounds(channel.getX() - 41, y, 38, 24);
    }
    void paint(Graphics &g) override {
        g.fillAll(theme::background);
        g.setColour(theme::secondary);
        g.drawHorizontalLine(canvas.getY() - 1, 0, (float)getWidth());
        const auto memoryBounds = heightMemoryButton.getBounds().getUnion(zoomMemoryButton.getBounds());
        const auto sliderBounds = noteHeight.getBounds().getUnion(zoom.getBounds());
        g.setColour(Colour(0xff4c4c4c)); g.fillRoundedRectangle(memoryBounds.toFloat(), 4.f);
        g.setColour(Colour(0xff343434)); g.fillRoundedRectangle(sliderBounds.toFloat(), 4.f);
        g.setColour(Colour(0xff393939)); g.drawVerticalLine(zoomMemoryButton.getX(), float(memoryBounds.getY()+1), float(memoryBounds.getBottom()-1));
        if (!hoverBounds.isEmpty()) {
            const auto box = hoverBounds.toFloat();
            g.setColour(Colours::black.withAlpha(.35f)); g.fillRoundedRectangle(box, 4.f);
            g.setColour(Colours::white.withAlpha(.08f)); g.drawRoundedRectangle(box.reduced(.5f), 4.f, 1.f);
            g.setFont(theme::font(13, true));
            g.setColour(theme::green);
            g.drawText(hoverPitch >= 0 ? pianoKeys::noteName(hoverPitch) : String::fromUTF8("\u2014"),
                       hoverBounds.withTrimmedLeft(10).withWidth(44), Justification::centredLeft, false);
            if (hoverPitch >= 0) {
                g.setFont(theme::font(11));
                g.setColour(theme::secondary);
                g.drawText(String(hoverPitch), hoverBounds.withTrimmedRight(10), Justification::centredRight, false);
            }
        }
        g.setColour(Colour(0xff242424)); g.drawVerticalLine(zoom.getX(), float(sliderBounds.getY()+1), float(sliderBounds.getBottom()-1));
        g.setColour(theme::secondary);
        g.setFont(theme::font(11));
        g.drawText("Shift: mover e redimensionar sem encaixe", 10, velocity.getY(),
                   std::max(0, filterLabel.getX() - 15), 24, Justification::centredLeft);
        g.drawText("Velocity", velocity.getX() - 56, velocity.getY(), 52, 24,
                   Justification::centredLeft);
        g.drawText(String(clip ? (int)clip->midi->notes.size() : 0) + " notas", getWidth() - 90,
                   velocity.getY(), 80, 24, Justification::centredRight);
        if (clip && clip->frozenMIDI.value_or(false))
            g.drawText("Item congelado: descongele antes de editar as notas.", 10, getHeight() - 25, getWidth() - 20, 20, Justification::centred);
    }
    bool keyPressed(const KeyPress &key) override {
        // Text fields own their editing history, even when it is empty.
        // Never let a declined text shortcut undo the project behind the field.
        if (dynamic_cast<TextEditor *>(Component::getCurrentlyFocusedComponent()))
            return retryEditorShortcut(key);
        return canvas.keyPressed(key);
    }

  private:
    const bool followGrid;
    Session &session;
    Appearance &appearance;
    ID itemID, projectID, trackID, previewTrack, pressedTrack;
    int hoverPitch = -1, pressedKey = -1;
    static constexpr int hoverWidth = 96;
    juce::Rectangle<int> hoverBounds;
    ComboBox trackPicker;
    std::vector<ID> pickerTracks;
    void refreshTrackPicker(bool selectionOnly = false) {
        if (!followGrid) return;
        const auto *song = session.song();
        std::vector<ID> ids;
        if (song) for (const auto &track : song->tracks) ids.push_back(track.id);
        if (!selectionOnly && ids != pickerTracks) {
            pickerTracks = ids;
            trackPicker.clear(dontSendNotification);
            int index = 0;
            if (song) for (const auto &track : song->tracks) {
                ++index;
                trackPicker.addItem(String(index) + "  " + text(track.name), index);
            }
        }
        const auto at = std::find(pickerTracks.begin(), pickerTracks.end(), previewTrack);
        trackPicker.setSelectedId(at == pickerTracks.end() ? 0 : int(at - pickerTracks.begin()) + 1, dontSendNotification);
    }
    String trackName;
    std::optional<jaras::AudioClip> clip;
    std::optional<ClipTempo> timing;
    std::vector<timelineGrid::Section> rulerSections;
    bool freePositioning(ModifierKeys modifiers) const {
        return !appearance.midiSnapEnabled() || modifiers.isShiftDown();
    }
    uint64 revision = ~uint64(0), velocityRevision = 0;
    std::set<ID> lastVelocitySelection;
    bool mixedVelocity = false;
    int velocityReference = 100;
    Label pitchLabel, octaveLabel;
    TextButton pitchDown{"-"}, pitchUp{"+"}, octaveDown{"-12"}, octaveUp{"+12"};
    void transposeNotes(int amount) {
        if (!editable() || !clip || !clip->midi) return;
        auto next = *clip->midi;
        bool changed = false;
        for (auto &note : next.notes) {
            if (!canvas.selected.empty() && !canvas.selected.count(note.id)) continue;
            const auto pitch = jlimit(0, 127, note.pitch + amount);
            if (pitch != note.pitch) { note.pitch = pitch; changed = true; }
        }
        if (changed) commit(next);
    }
    void setSelectedVelocity(int value) {
        if (!editable() || canvas.selected.empty()) return;
        auto next = *clip->midi;
        bool changed = false;
        for (auto& note : next.notes) {
            if (canvas.selected.count(note.id) && canvas.visible(note) && note.velocity != value) {
                note.velocity = value;
                changed = true;
            }
        }
        if (changed) commit(next);
    }
    std::function<void(String)> error;
    Component editTools;
    Viewport editToolsViewport;
    Label gridLabel, creationLabel, swingPercent, filterLabel;
    TextButton midiSnap;
    TextButton quantize{String::fromUTF8("Quantizar…")};
    TextButton heightMemoryButton, zoomMemoryButton;
    ComboBox division, mode, channel;
    ParameterSlider zoom, noteHeight, swing, velocity, creationVelocity;
    std::optional<double> zoomMemory, heightMemory;
    static void configureZoomSlider(Slider &slider, const char *axis, const char *id, const char *title,
                                    double minimum, double maximum, double initial) {
        slider.setComponentID(id);
        slider.setTitle(localization::translate(title));
        slider.setTooltip(slider.getTitle());
        slider.getProperties().set("zoomAxis", axis);
        slider.setRange(minimum, maximum, 0);
        slider.setValue(initial, dontSendNotification);
        slider.setSliderStyle(Slider::LinearHorizontal);
        slider.setTextBoxStyle(Slider::NoTextBox, false, 0, 0);
    }
    static void configureZoomMemory(TextButton &button, Slider &slider, std::optional<double> &memory,
                                    const char *icon, const char *id, const char *title) {
        button.setComponentID(id);
        button.setTitle(localization::translate(title));
        button.setTooltip(button.getTitle());
        button.getProperties().set("icon", icon);
        button.getProperties().set("iconSize", 15.f);
        button.getProperties().set("zoomSegment", true);
        button.onClick = [&button, &slider, &memory] {
            if (memory) {
                const double target = *memory;
                memory.reset();
                button.setToggleState(false, dontSendNotification);
                slider.setValue(target, sendNotificationSync);
            } else if (slider.getValue() > slider.getMinimum()) {
                memory = slider.getValue();
                button.setToggleState(true, dontSendNotification);
                slider.setValue(slider.getMinimum(), sendNotificationSync);
            }
        };
    }
    bool editable() const {
        return clip && (!followGrid || (clip->startTime <= session.transport().editPosition &&
                                        session.transport().editPosition < clip->startTime + clip->duration)) &&
               !clip->frozenMIDI.value_or(false) && !session.busy &&
               !session.transport().playing && !session.transport().subPlay.playing &&
               !session.audio.isRecording() && session.project().id == projectID;
    }
    void guarded(const std::function<void()> &work) {
        try {
            work();
        } catch (const std::exception &e) {
            error(String::fromUTF8(e.what()));
        }
    }
    bool commit(const jaras::MIDIItem &next) {
        if (!editable()) {
            refresh();
            return false;
        }
        bool applied = false;
        guarded([&] {
            if (session.revision != revision)
                throw std::runtime_error("O projeto mudou durante a edição. Tente novamente.");
            session.edit([&](jaras::Project &p) { midiEditing::replace(p, itemID, next); });
            applied = true;
        });
        refresh();
        return applied;
    }
    void updateSwingLabel() {
        swingPercent.setText(String(roundToInt(swing.getValue() * 100)) + "%", dontSendNotification);
    }
    void changeGrid() {
        if (!clip)
            return;
        auto next = *clip->midi;
        next.division = division.getSelectedId();
        next.mode =
            std::array<std::string, 4>{"straight", "triplet", "dotted",
                                       "swing"}[(size_t)jlimit(0, 3, mode.getSelectedId() - 1)];
        next.swing = swing.getValue();
        commit(next);
    }
    void refresh() {
        revision = session.revision;
        clip.reset();
        trackName.clear();
        trackID.clear();
        refreshTrackPicker();
        if (!itemID.empty() && session.project().id == projectID)
            for (const auto &song : session.project().songs)
                for (const auto &track : song.tracks)
                    for (const auto &item : track.clips)
                        if (item.id == itemID && item.midi) {
                            clip = item;
                            trackName = text(track.name);
                            trackID = track.id;
                        }
        if (clip) {
            if (!followGrid)
                if (auto *window = findParentComponentOfClass<DocumentWindow>(); window && window->getName() != trackName)
                    window->setName(trackName);
            const auto* song = session.song();
            timing.emplace(*clip, song);
            if (!followGrid && song)
                rulerSections = timelineGrid::rulerSections(*song, timelineGrid::scrollEnd(song));
            division.setSelectedId(clip->midi->division, dontSendNotification);
            mode.setSelectedId(clip->midi->mode == "triplet"  ? 2
                               : clip->midi->mode == "dotted" ? 3
                               : clip->midi->mode == "swing"  ? 4
                                                              : 1,
                               dontSendNotification);
            swing.setValue(clip->midi->swing, dontSendNotification);
        } else {
            timing.reset();
            rulerSections.clear();
        }
        swing.setVisible(mode.getSelectedId() == 4);
        swingPercent.setVisible(swing.isVisible());
        updateSwingLabel();
        canvas.sync();
        resized();
        repaint();
    }
    void refreshMIDISnap() {
        const bool enabled = appearance.midiSnapEnabled();
        if (midiSnap.getToggleState() == enabled && midiSnap.getTooltip().isNotEmpty()) return;
        midiSnap.setToggleState(enabled, dontSendNotification);
        midiSnap.setTooltip(localization::translate(enabled ? "Snap on — Shift temporarily disables snapping" : "Snap off — free positioning"));
    }
    void timerCallback() override {
        refreshMIDISnap();
        if (revision != session.revision && !canvas.dragging())
            refresh();
        const bool enabled = editable();
        for (auto *component : std::initializer_list<Component *>{&division, &mode, &swing,
                                                                  &quantize})
            component->setEnabled(enabled);
        if (followGrid) {
            creationVelocity.setEnabled(enabled);
            if (clip) canvas.followCursor();
        }
        for (auto *button : {&pitchDown, &pitchUp, &octaveDown, &octaveUp})
            button->setEnabled(enabled && clip && clip->midi && !clip->midi->notes.empty());
        velocity.setEnabled(enabled && !canvas.selected.empty());
        if (lastVelocitySelection != canvas.selected || velocityRevision != revision) {
            lastVelocitySelection = canvas.selected;
            velocityRevision = revision;
            std::optional<int> first;
            mixedVelocity = false;
            if (clip && !canvas.selected.empty()) {
                for (const auto& note : clip->midi->notes) if (canvas.selected.count(note.id)) {
                    if (!first) first = note.velocity;
                    else if (note.velocity != *first) { mixedVelocity = true; break; }
                }
            }
            velocityReference = first.value_or(100);
            velocity.setValue(velocityReference,dontSendNotification);
            velocity.updateText();
        }
        quantize.setEnabled(enabled && canvas.hasVisibleNotes());
        canvas.repaint();
    }
    void openQuantize() {
        if (!editable())
            return;
        class Options final : public Component {
          public:
            Options(std::function<void(double, bool)> apply) {
                addAndMakeVisible(strength);
                addAndMakeVisible(ends);
                addAndMakeVisible(ok);
                addAndMakeVisible(cancel);
                strength.setRange(0, 100, 1);
                strength.setValue(100, dontSendNotification);
                strength.setTextValueSuffix("%");
                strength.setSliderStyle(Slider::LinearHorizontal);
                strength.setTextBoxStyle(Slider::TextBoxRight, false, 50, 24);
                auto close = [this] {
                    if (auto *box = findParentComponentOfClass<CallOutBox>())
                        box->dismiss();
                };
                ok.onClick = [this, apply, close] {
                    apply(strength.getValue() / 100., ends.getToggleState());
                    close();
                };
                cancel.onClick = close;
                setSize(340, 160);
            }
            void paint(Graphics &g) override {
                g.setColour(Colours::white);
                g.setFont(theme::font(13, true));
                g.drawText("Quantizar notas selecionadas", 16, 8, 310, 28,
                           Justification::centredLeft);
            }
            void resized() override {
                strength.setBounds(16, 42, 308, 26);
                ends.setBounds(16, 78, 310, 26);
                cancel.setBounds(16, 120, 85, 26);
                ok.setBounds(239, 120, 85, 26);
            }

          private:
            ParameterSlider strength;
            ToggleButton ends{String::fromUTF8("Quantizar também o final das notas")};
            TextButton ok{localization::translate("Quantizar")}, cancel{localization::translate("Cancelar")};
        };
        const auto safe = SafePointer<MIDIEditorPanel>(this);
        CallOutBox::launchAsynchronously(
            std::make_unique<Options>([safe](double amount, bool ends) {
                if (!safe || !safe->clip)
                    return;
                auto next = *safe->clip->midi;
                auto chosen = safe->canvas.selected;
                if (chosen.empty())
                    for (const auto &note : next.notes)
                        if (safe->canvas.visible(note))
                            chosen.insert(note.id);
                midiEditing::quantize(next, chosen, amount, ends);
                safe->commit(next);
            }),
            quantize.getScreenBounds(), nullptr);
    }
    class Canvas final : public Component, private ScrollBar::Listener {
      public:
        explicit Canvas(MIDIEditorPanel &owner) : p(owner), horizontal(false), vertical(true) {
            setWantsKeyboardFocus(true);
            addAndMakeVisible(horizontal);
            addAndMakeVisible(vertical);
            horizontal.addListener(this);
            vertical.addListener(this);
        }
        double scale = 100;
        int filter = 0;
        std::set<ID> selected;
        bool dragging() const { return gesture != 0; }
        bool visible(const jaras::MIDINote &note) const {
            return filter == 0 || note.channel == filter;
        }
        bool hasVisibleNotes() const {
            return std::any_of(draft.notes.begin(), draft.notes.end(),
                               [this](const auto &note){ return visible(note); });
        }
        void pruneSelection() {
            std::set<ID> keep;
            for (const auto &note : draft.notes)
                if (visible(note) && selected.count(note.id))
                    keep.insert(note.id);
            selected = std::move(keep);
        }
        void sync() {
            gesture = 0;
            draft = p.clip ? *p.clip->midi : jaras::MIDIItem{};
            pruneSelection();
            if (!centred && getHeight() > 100) {
                int low = 127, high = 0;
                for (const auto &note : draft.notes) {
                    low = std::min(low, note.pitch);
                    high = std::max(high, note.pitch);
                }
                const double pitch = draft.notes.empty() ? 60. : (low + high) * .5;
                yOffset = std::max(0., (127.5 - pitch) * keyHeight - (getHeight() - 36) * .5);
                centred = true;
            }
            updateRanges();
        }
        void resized() override {
            horizontal.setBounds(64, getHeight() - 12, std::max(0, getWidth() - 76), 12);
            vertical.setBounds(getWidth() - 12, 24, 12, std::max(0, getHeight() - 36));
            if (!centred)
                sync();
            else
                updateRanges();
        }
        void setKeyHeight(double value) {
            const double center = std::max(0, getHeight() - 36) * .5;
            yOffset = (yOffset + center) * value / keyHeight - center;
            keyHeight = value;
            updateRanges();
        }
        void followCursor() {
            const auto position = cursorBeat();
            if (!std::isfinite(previousCursor) || position != previousCursor) {
                previousCursor = position;
                xOffset = position - horizontal.getCurrentRangeSize() / 2;
                updateRanges();
            }
        }
        void updateRanges() {
            double end = 16;
            if (p.clip && p.timing)
                end = p.timing->sourceAt(p.clip->startTime + p.clip->duration) * draft.sourceBPM / 60.;
            for (const auto &note : draft.notes)
                end = std::max(end, note.start + note.length);
            const double view = std::max(1, getWidth() - 76) / scale;
            const double padding = p.followGrid ? view / 2 : 0;
            horizontal.setRangeLimits(-padding, std::max(view - padding, end + 4 + padding));
            horizontal.setCurrentRange(xOffset, view);
            xOffset = horizontal.getCurrentRangeStart();
            vertical.setRangeLimits(0, 128 * keyHeight);
            const double rows = std::max(1, getHeight() - 36) / keyHeight;
            yOffset = pianoKeys::topRow(yOffset / keyHeight, rows) * keyHeight;
            vertical.setCurrentRange(yOffset, std::max(1, getHeight() - 36));
            yOffset = vertical.getCurrentRangeStart();
            repaint();
        }
        void drawNotes(Graphics& g, juce::Rectangle<int> content) {
                for (const auto &note : draft.notes)
                    if (visible(note)) {
                        auto r = noteRect(note);
                        if (!r.intersects(content.toFloat()))
                            continue;
                        g.setColour(pianoKeys::noteColour(pianoKeys::pitchColourKey(note.pitch)).withAlpha(
                            selected.count(note.id) ? 1.f : .55f + note.velocity / 127.f * .25f));
                        g.fillRoundedRectangle(r, 2);
                        if (selected.count(note.id)) {
                            g.setColour(Colours::white);
                            g.drawRect(r.reduced(.5f), 1);
                        }
                        drawPianoNoteLabel(g,r,note.pitch,note.velocity);
                    }
            if (p.followGrid && gesture == 5) {
                g.setColour(theme::green.withAlpha(.18f)); g.fillRect(box);
            }
        }
        void paint(Graphics &g) override {
            g.fillAll(Colour(0xff242424));
            const auto content = area();
            std::vector<timelineGrid::Tick> marks;
            if (const auto* song = p.session.song(); p.timing && song) {
                const auto [start, end, pixelsPerSecond] = rulerExtent();
                const int divisions = song->timeSettings ? song->timeSettings->divisions : 4;
                marks = timelineGrid::ticks(p.rulerSections, divisions, std::max(0., start), end, pixelsPerSecond, true);
            }
            const auto tickX = [this](double time) {
                return x(p.timing->sourceAt(time) * draft.sourceBPM / 60.);
            };
            {
                Graphics::ScopedSaveState save(g);
                g.reduceClipRegion(content);
                for (int pitch = 0; pitch < 128; ++pitch) {
                    const auto y = rowY(pitch);
                    if (y > content.getBottom() || y + keyHeight < 24)
                        continue;
                    g.setColour(Colour(black(pitch) ? 0xff1b1b1b : 0xff252525));
                    g.fillRect(64.f, y, (float)content.getWidth(), (float)keyHeight);
                    if (pitch % 12 == 0 || keyHeight >= 5) {
                        g.setColour(Colour(pitch % 12 == 0 ? 0xff525252 : 0xff333333));
                        g.drawHorizontalLine((int)(y + keyHeight - 1), 64, (float)content.getRight());
                    }
                }
                for (const auto& tick : marks) {
                    if (!tick.drawsInGrid || !tick.primary) continue;
                    g.setColour(theme::green.withAlpha(.48f));
                    g.drawVerticalLine(roundToInt(tickX(tick.time)), 24, (float)content.getBottom());
                }
                // The item's grid (1/16, triplet, dotted, swing) draws the subdivision lines,
                // thinned by powers of two so they stay at least 4 pixels apart.
                if (const double step = midiEditing::step(draft); step > 0) {
                    const double first = beatAt(content.getX()), last = beatAt(content.getRight());
                    const double pixels = std::abs(x(first + step) - x(first));
                    int stride = 1;
                    while (stride * pixels < 4 && stride < (1 << 20)) stride *= 2;
                    g.setColour(theme::green.withAlpha(.18f));
                    for (int index = std::max(0, int(std::floor(first / step)) / stride * stride); index < (1 << 30); index += stride) {
                        const double beat = midiEditing::line(draft, index);
                        if (beat > last) break;
                        g.drawVerticalLine(roundToInt(x(beat)), 24, (float)content.getBottom());
                    }
                }
                if (p.clip && p.timing) {
                    const auto left = float(content.getX()), right = float(content.getRight());
                    const double end = p.timing->sourceAt(p.clip->startTime + p.clip->duration);
                    const auto itemLeft = jlimit(left, right, x(p.clip->sourceOffset * draft.sourceBPM / 60.));
                    const auto itemRight = jlimit(itemLeft, right, x(end * draft.sourceBPM / 60.));
                    g.setColour(Colours::white.withAlpha(.035f));
                    g.fillRect(itemLeft, 24.f, itemRight - itemLeft, (float)content.getHeight());
                    drawNotes(g, content);
                    g.setColour(Colours::black.withAlpha(.25f));
                    g.fillRect(left, 24.f, itemLeft - left, (float)content.getHeight());
                    g.fillRect(itemRight, 24.f, right - itemRight, (float)content.getHeight());
                    g.setColour(theme::green);
                    g.drawVerticalLine(roundToInt(x(cursorBeat())), 24, (float)content.getBottom());
                }
                if (gesture == 5) {
                    g.setColour(theme::green.withAlpha(.15f));
                    g.fillRect(box);
                    g.setColour(theme::green);
                    g.drawRect(box);
                }
            }
            {
                Graphics::ScopedSaveState keys(g);
                g.reduceClipRegion(0, 24, 64, std::max(0, content.getBottom() - 24));
                g.setColour(Colour(0xff1f1f1f));
                g.fillRect(0, 24, 64, std::max(0, content.getBottom() - 24));
                const int high = jlimit(0, 127, 127 - int(std::floor(yOffset / keyHeight)));
                const int low = jlimit(0, 127, high - int(std::ceil(content.getHeight() / keyHeight)) - 1);
                std::set<int> playing;
                const auto &transport = p.session.transport();
                if (transport.playing && p.timing) {
                    const double beat = cursorBeat();
                    for (const auto &note : draft.notes)
                        if (visible(note) && note.start <= beat && beat < note.start + note.length) playing.insert(note.pitch);
                }
                pianoKeys::draw(g, low, high, float(keyHeight), 0.f, 63.f, [this](int pitch) { return rowY(pitch); },
                                p.litKeys(std::move(playing)), 10.f);
            }
            g.setFont(theme::font(10));
            g.setColour(Colour(0xff171717));
            g.fillRect(0, 0, getWidth(), 24);
            g.setColour(theme::green);
            for (const auto& tick : marks) {
                const int position = roundToInt(tickX(tick.time));
                g.setColour(theme::green.withAlpha(tick.primary ? .48f : .18f));
                g.drawVerticalLine(position, tick.primary ? 0.f : 19.f, 24.f);
                if (tick.label.isNotEmpty()) {
                    g.setColour(theme::green);
                    g.drawText(tick.label, position + 3, 2, 55, 20, Justification::centredLeft);
                }
            }
            g.setColour(theme::green);
            const float cursor = x(cursorBeat());
            if (p.timing && cursor >= 64 && cursor <= content.getRight()) {
                Path head;
                head.addTriangle(cursor-5, 0, cursor+5, 0, cursor, 7);
                g.fillPath(head);
            }
        }
        int keyboardPitch(juce::Point<float> point) const {
            return pianoKeys::pitchAt(point, pitchAt(point.y), float(keyHeight), 0.f, 63.f,
                                      [this](int pitch) { return rowY(pitch); });
        }
        void mouseDown(const MouseEvent &e) override {
            if (!p.followGrid && e.x < 64 && e.y >= 24 && e.y < area().getBottom() && e.mods.isLeftButtonDown()) {
                gesture = 8;
                p.pressKey(keyboardPitch(e.position));
                return;
            }
            if (!p.followGrid) grabKeyboardFocus();
            origin = e.position;
            original = draft;
            anchor.clear();
            moved = false;
            if (!p.followGrid && e.y < 24 && e.x >= 64 && e.mods.isLeftButtonDown() && p.clip && !p.session.busy) {
                gesture = 6;
                return;
            }
            if (!p.editable()) return;
            if (!area().contains(e.getPosition()))
                return;
            if (e.mods.isPopupMenu()) {
                gesture = 7;
                return;
            }
            for (auto it = draft.notes.rbegin(); it != draft.notes.rend(); ++it)
                if (visible(*it) && noteRect(*it).contains(e.position)) {
                    if (e.mods.isCtrlDown()) {
                        if (selected.count(it->id)) {
                            selected.erase(it->id);
                            gesture = 0;
                            repaint();
                            return;
                        }
                        selected.insert(it->id);
                    } else if (!selected.count(it->id))
                        selected = {it->id};
                    anchor = it->id;
                    const auto r = noteRect(*it);
                    const float edge = std::min(6.f, r.getWidth() / 3);
                    gesture = e.x <= r.getX() + edge ? 2 : e.x >= r.getRight() - edge ? 3 : 1;
                    repaint();
                    return;
                }
            if (!e.mods.isLeftButtonDown() || e.getNumberOfClicks() != 2) {
                selected.clear();
                gesture = 5;
                box = {};
                repaint();
                return;
            }
            if (p.followGrid && p.clip) {
                const auto& v = p.previewGeometry;
                const double when = v.left+(e.x-v.keys)/v.pixelsPerSecond;
                if (when < p.clip->startTime || when >= p.clip->startTime+p.clip->duration) return;
            }
            jaras::MIDINote note{uuid(),
                                 midiEditing::snap(draft, beatAt(e.x), p.freePositioning(e.mods)),
                                 midiEditing::step(draft),
                                 pitchAt(e.y),
                                 (int)p.creationVelocity.getValue(),
                                 std::max(1, filter)};
            draft.notes.push_back(note);
            selected = {note.id};
            anchor = note.id;
            gesture = 4;
            repaint();
        }
        void mouseDrag(const MouseEvent &e) override {
            if (!gesture)
                return;
            if (gesture == 8) {
                p.pressKey(keyboardPitch({jlimit(0.f, 62.f, e.position.x), e.position.y}));
                return;
            }
            if (!p.followGrid) p.setHoverPitch(e.y >= 24 ? pitchAt(e.y) : -1);
            moved = moved || e.getDistanceFromDragStart() > 3;
            if (gesture == 6 || (gesture == 7 && !moved))
                return;
            if (gesture == 7) gesture = 5;
            if (!p.editable()) {
                cancel();
                return;
            }
            if (gesture == 5) {
                box = juce::Rectangle<float>::leftTopRightBottom(
                    std::min(origin.x, e.position.x), std::min(origin.y, e.position.y),
                    std::max(origin.x, e.position.x), std::max(origin.y, e.position.y));
                selected.clear();
                for (const auto &note : draft.notes)
                    if (visible(note) && box.intersects(noteRect(note)))
                        selected.insert(note.id);
            } else if (gesture == 4) {
                auto &note = draft.notes.back();
                note.length = std::max(midiEditing::minimum,
                                       midiEditing::snap(draft, beatAt(e.x), p.freePositioning(e.mods)) -
                                           note.start);
                note.pitch = pitchAt(e.y);
            } else {
                draft = original;
                auto found = std::find_if(original.notes.begin(), original.notes.end(),
                                          [&](const auto &n) { return n.id == anchor; });
                if (found == original.notes.end())
                    return;
                const double base = found->start + (gesture == 3 ? found->length : 0);
                const double delta = midiEditing::snap(draft, base + (p.followGrid ? beatAt(e.x)-beatAt(origin.x) : (e.x-origin.x)/scale),
                                                       p.freePositioning(e.mods)) -
                                     base;
                midiEditing::transform(draft, selected, delta, pitchAt(e.y) - pitchAt(origin.y),
                                       gesture == 2   ? -1
                                       : gesture == 3 ? 1
                                                      : 0);
            }
            repaint();
            p.repaint();
        }
        void mouseUp(const MouseEvent &e) override {
            const int kind = gesture;
            gesture = 0;
            box = {};
            if (kind == 8) {
                p.pressKey(-1);
                repaint();
                return;
            }
            if (kind == 7 && p.editable()) {
                showNoteMenu(e);
            } else if (kind == 6 && !moved && p.clip && p.timing && !p.session.busy &&
                e.y >= 0 && e.y < 24 && e.x >= 64) {
                const double source = beatAt(e.x) * 60. / draft.sourceBPM;
                double time = p.timing->timeAt(source, false);
                if (const auto* song = p.session.song()) {
                    time = timelineGrid::snapCursor(time, *song, rulerExtent()[2], p.freePositioning(e.mods), &p.rulerSections);
                }
                time = jlimit(p.clip->startTime, p.clip->startTime + p.clip->duration, time);
                p.guarded([&] { p.session.command(p.session.transport().playing ? jaras::CommandKind::seek
                                                                              : jaras::CommandKind::editSeek, {}, time); });
            } else if (kind >= 1 && kind <= 4) {
                bool changed = draft.notes.size() != original.notes.size();
                if (!changed)
                    for (size_t i = 0; i < draft.notes.size(); ++i)
                        if (!midiEditing::equal(draft.notes[i], original.notes[i])) {
                            changed = true;
                            break;
                        }
                if (changed)
                    p.commit(draft);
            }
            repaint();
            p.repaint();
        }
        void showNoteMenu(const MouseEvent &event) {
            PopupMenu menu;
            auto targets = selected;
            const auto start = midiEditing::snap(draft, beatAt(event.position.x), p.freePositioning(event.mods));
            if (const auto* note = noteAt(event.position)) {
                if (!targets.count(note->id)) targets = {note->id};
                selected = targets;
                menu.addItem(1, "Copy");
                menu.addItem(2, "Cut");
                menu.addSeparator();
                PopupMenu velocities, channels;
                for (int value = 1; value <= 127; ++value) velocities.addItem(100 + value, String(value));
                for (int value = 1; value <= 16; ++value) channels.addItem(300 + value, String(value));
                menu.addSubMenu("Velocity", velocities);
                menu.addSubMenu("Channel", channels);
            } else {
                if (clipboard.empty() || (p.followGrid && p.timing && p.clip &&
                    (start < p.clip->sourceOffset * draft.sourceBPM / 60. ||
                     start >= p.timing->sourceAt(p.clip->startTime + p.clip->duration) * draft.sourceBPM / 60.))) return;
                menu.addItem(3, "Paste");
            }
            const auto panel = SafePointer<MIDIEditorPanel>(&p);
            menu.showMenuAsync(PopupMenu::Options().withTargetScreenArea({event.getScreenX(), event.getScreenY(), 1, 1}),
                [panel, targets = std::move(targets), start, item = p.itemID, project = p.projectID,
                 revision = p.revision](int action) {
                    if (!panel || action == 0 || !panel->editable() || panel->itemID != item ||
                        panel->projectID != project || panel->session.revision != revision) return;
                    auto& canvas = panel->canvas;
                    if (action == 1 || action == 2) canvas.copySelection(targets, action == 2);
                    else if (action == 3) canvas.pasteNotes(start);
                    else canvas.setSelectionValue(targets, action >= 300, action >= 300 ? action - 300 : action - 100);
                });
        }
        void copySelection(const std::set<ID>& targets, bool cut) {
            std::vector<jaras::MIDINote> notes;
            for (const auto& note : draft.notes) if (visible(note) && targets.count(note.id)) notes.push_back(note);
            if (notes.empty()) return;
            clipboard = std::move(notes);
            if (!cut) return;
            auto next = draft;
            next.notes.erase(std::remove_if(next.notes.begin(), next.notes.end(), [&](const auto& note) {
                return visible(note) && targets.count(note.id);
            }), next.notes.end());
            if (p.commit(next)) selected.clear();
        }
        void pasteNotes(double start) {
            if (clipboard.empty()) return;
            const auto first = std::min_element(clipboard.begin(), clipboard.end(),
                [](const auto& a, const auto& b) { return a.start < b.start; })->start;
            auto next = draft;
            std::set<ID> inserted;
            for (auto note : clipboard) {
                note.id = uuid();
                note.start = std::max(0., start) + (note.start - first);
                if (visible(note)) inserted.insert(note.id);
                next.notes.push_back(std::move(note));
            }
            if (p.commit(next)) { selected = std::move(inserted); repaint(); }
        }
        void setSelectionValue(const std::set<ID>& ids, bool channel, int value) {
            auto next = draft;
            bool changed = false;
            for (auto& note : next.notes) {
                if (!visible(note) || !ids.count(note.id)) continue;
                auto& field = channel ? note.channel : note.velocity;
                changed = changed || field != value;
                field = value;
            }
            if (changed && p.commit(next)) pruneSelection();
        }
        const jaras::MIDINote* noteAt(juce::Point<float> point) const {
            for (auto it = draft.notes.rbegin(); it != draft.notes.rend(); ++it)
                if (visible(*it) && noteRect(*it).contains(point)) return &*it;
            return nullptr;
        }
        MouseCursor cursorAt(juce::Point<float> point) const {
            const int keys = p.followGrid ? p.previewGeometry.keys : 64;
            const int ruler = p.followGrid ? p.previewGeometry.ruler : 24;
            if (point.x < keys) return MouseCursor::NormalCursor;
            if (point.y < ruler) return MouseCursor::PointingHandCursor;
            if (!p.editable()) return MouseCursor::NormalCursor;
            if (const auto* note = noteAt(point)) {
                const auto rect = noteRect(*note);
                const float edge = std::min(6.f, rect.getWidth() / 3);
                return point.x <= rect.getX() + edge || point.x >= rect.getRight() - edge
                    ? MouseCursor::LeftRightResizeCursor : MouseCursor::DraggingHandCursor;
            }
            return MouseCursor::CrosshairCursor;
        }
        void mouseMove(const MouseEvent &event) override {
            setMouseCursor(cursorAt(event.position));
            if (!p.followGrid) p.setHoverPitch(event.y >= 24 && event.y < area().getBottom() ? keyboardOrRow(event.position) : -1);
        }
        void mouseExit(const MouseEvent &) override {
            setMouseCursor(MouseCursor::NormalCursor);
            if (!p.followGrid) p.setHoverPitch(-1);
        }
        int keyboardOrRow(juce::Point<float> point) const {
            return point.x < 64 ? keyboardPitch(point) : pitchAt(point.y);
        }
        void mouseWheelMove(const MouseEvent &e, const MouseWheelDetails &d) override {
            if (e.mods.isAltDown()) {
                vertical.setCurrentRangeStart(yOffset - d.deltaY * 300);
            } else if (e.mods.isCtrlDown()) {
                if (!d.isInertial) p.setPreviewHeight(keyHeight * std::pow(1.3,d.deltaY * 4));
            } else if (e.mods.isShiftDown() || e.mods.isLeftButtonDown() || std::abs(d.deltaX) > std::abs(d.deltaY)) {
                const auto delta = std::abs(d.deltaX) > std::abs(d.deltaY) ? d.deltaX : d.deltaY;
                horizontal.setCurrentRangeStart(xOffset - delta * 500 / scale);
            } else if (!d.isInertial && d.deltaY != 0) {
                const auto anchor = beatAt(std::max(64, e.x));
                p.zoom.setValue(scale * std::pow(1.3, d.deltaY * 4), sendNotificationSync);
                horizontal.setCurrentRangeStart(anchor - std::max(0, e.x - 64) / scale, sendNotificationSync);
            }
        }
        bool keyPressed(const KeyPress &key) override {
            if (!p.editable())
                return false;
            const int code = key.getKeyCode();
            if (code == KeyPress::escapeKey && gesture) {
                cancel();
                return true;
            }
            if (key.getModifiers().isCtrlDown() && !key.getModifiers().isAltDown() &&
                !key.getModifiers().isShiftDown() && (code == 'A' || code == 'a' || code == 1)) {
                selected.clear();
                for (const auto &note : draft.notes)
                    if (visible(note))
                        selected.insert(note.id);
                repaint();
                return true;
            }
            if (key.getModifiers().isCtrlDown() && !key.getModifiers().isAltDown() &&
                (code == 'Z' || code == 'z' || code == 26)) {
                cancel();
                p.guarded([&] {
                    if (key.getModifiers().isShiftDown())
                        p.session.redo();
                    else
                        p.session.undo();
                });
                p.refresh();
                return true;
            }
            if (key.getModifiers().isCtrlDown() && !key.getModifiers().isAltDown() && !key.getModifiers().isShiftDown()) {
                if (code == 'C' || code == 'c' || code == 3) { copySelection(selected, false); return true; }
                if (code == 'X' || code == 'x' || code == 24) { copySelection(selected, true); return true; }
                if (code == 'V' || code == 'v' || code == 22) {
                    const double start = p.clip->sourceOffset * draft.sourceBPM / 60.;
                    pasteNotes(midiEditing::snap(draft, std::max(start, cursorBeat()), p.freePositioning(key.getModifiers())));
                    return true;
                }
            }
            if (code == KeyPress::deleteKey || code == KeyPress::backspaceKey) {
                if (selected.empty())
                    return true;
                auto next = draft;
                next.notes.erase(std::remove_if(next.notes.begin(), next.notes.end(),
                                                [&](const auto &n) {
                                                    return visible(n) && selected.count(n.id);
                                                }),
                                 next.notes.end());
                p.commit(next);
                return true;
            }
            return false;
        }

      private:
        MIDIEditorPanel &p;
        inline static std::vector<jaras::MIDINote> clipboard;
        ScrollBar horizontal, vertical;
        double xOffset = 0, yOffset = 0, keyHeight = 18;
        bool centred = false, moved = false;
        int gesture = 0;
        ID anchor;
        jaras::MIDIItem draft, original;
        Point<float> origin;
        juce::Rectangle<float> box;
        double previousCursor = std::numeric_limits<double>::quiet_NaN();
        double cursorBeat() const {
            return p.timing ? p.timing->sourceAt(p.session.transport().playing || p.session.transport().paused
                                                  ? p.session.transport().position
                                                  : p.session.transport().editPosition) * draft.sourceBPM / 60. : 0;
        }
      public:
        juce::Rectangle<int> area() const {
            if (p.followGrid) {
                const auto& v=p.previewGeometry;
                return {v.keys,v.ruler,std::max(0,getWidth()-v.keys-13),std::max(0,getHeight()-v.ruler-13)};
            }
            return {64,24,std::max(0,getWidth()-76),std::max(0,getHeight()-36)};
        }
      private:
        std::array<double, 3> rulerExtent() const {
            const auto bounds = area();
            const double start = p.timing->timeAt(beatAt(bounds.getX()) * 60. / draft.sourceBPM, false);
            const double end = p.timing->timeAt(beatAt(bounds.getRight()) * 60. / draft.sourceBPM, false);
            return {start, end, std::max(1, bounds.getWidth()) / std::max(1e-9, end - start)};
        }
        float x(double beat) const {
            if (p.followGrid && p.timing) {
                const auto& v=p.previewGeometry;
                return float(v.keys+(p.timing->timeAt(beat*60/draft.sourceBPM,false)-v.left)*v.pixelsPerSecond);
            }
            return float(64+(beat-xOffset)*scale);
        }
        float rowY(int pitch) const {
            const auto& v=p.previewGeometry;
            return p.followGrid ? float(v.ruler+(127-pitch-v.topPitch)*v.height) : float(24+(127-pitch)*keyHeight-yOffset);
        }
        double beatAt(double pos) const {
            if (p.followGrid && p.timing) {
                const auto& v=p.previewGeometry;
                return std::max(0.,p.timing->sourceAt(v.left+(pos-v.keys)/v.pixelsPerSecond)*draft.sourceBPM/60);
            }
            return std::max(0.,xOffset+(pos-64)/scale);
        }
        int pitchAt(double y) const {
            const auto& v=p.previewGeometry;
            const double row=p.followGrid ? (y-v.ruler)/v.height+v.topPitch : (y-24+yOffset)/keyHeight;
            return jlimit(0,127,127-int(std::floor(row)));
        }
        static bool black(int pitch) {
            const int key = pitch % 12;
            return key == 1 || key == 3 || key == 6 || key == 8 || key == 10;
        }
        juce::Rectangle<float> noteRect(const jaras::MIDINote &note) const {
            const float inset = pianoKeys::noteInset(keyHeight);
            return {x(note.start), rowY(note.pitch) + inset, std::max(2.f,x(note.start+note.length)-x(note.start)),
                    std::max(1.f, (float)keyHeight - 2 * inset)};
        }
        void scrollBarMoved(ScrollBar *bar, double value) override {
            if (bar == &horizontal)
                xOffset = value;
            else
                yOffset = value;
            repaint();
        }
        void cancel() {
            gesture = 0;
            p.refresh();
        }
    } canvas;
};

// Sheet Music, opened from the Panel menu: the selected track's MIDI item as portrait sheets,
// with its own horizontal zoom, like the panel on macOS and iPadOS.
class SheetMusicPanel final : public Component, private Timer {
  public:
    SheetMusicPanel(Session& value, const ID& track, std::function<void(String)> failure)
        : session(value), selectedTrack(track), error(std::move(failure)) {
        setName("Sheet Music");
        title.setFont(theme::font(13, true));
        title.setColour(Label::textColourId, Colours::white);
        for (auto* button : {&zoomOut, &zoomIn}) {
            button->setColour(TextButton::buttonColourId, Colour(0xff454545));
            button->setMouseCursor(MouseCursor::PointingHandCursor);
        }
        zoomOut.setTooltip(TRANS("Afastar partitura"));
        zoomIn.setTooltip(TRANS("Aproximar partitura"));
        zoom.setSliderStyle(Slider::LinearHorizontal);
        zoom.setTextBoxStyle(Slider::NoTextBox, false, 0, 0);
        zoom.setRange(.24, 3.6);
        zoom.setSkewFactorFromMidPoint(1);
        zoom.setColour(Slider::thumbColourId, theme::green);
        zoom.setColour(Slider::trackColourId, theme::green.withAlpha(.6f));
        zoom.setTitle(TRANS("Zoom da partitura"));
        zoom.setValue(jlimit(.24, 3.6, zoomFile().loadFileAsString().getDoubleValue() > 0 ? zoomFile().loadFileAsString().getDoubleValue() : 1.),
                      dontSendNotification);
        zoom.onValueChange = [this] {
            zoomFile().getParentDirectory().createDirectory();
            zoomFile().replaceWithText(String(zoom.getValue(), 3));
            layoutSheets();
        };
        zoomOut.onClick = [this] { zoom.setValue(zoom.getValue() / 1.25, sendNotificationSync); };
        zoomIn.onClick = [this] { zoom.setValue(zoom.getValue() * 1.25, sendNotificationSync); };
        viewport.setViewedComponent(&sheets, false);
        viewport.setScrollBarsShown(true, true);
        sheets.seek = [this](double time) {
            if (session.busy) return;
            try {
                session.command(session.transport().playing ? jaras::CommandKind::seek : jaras::CommandKind::editSeek, {}, time);
            } catch (const std::exception& e) { if (error) error(String::fromUTF8(e.what())); }
        };
        for (Component* child : std::initializer_list<Component*>{&title, &zoomOut, &zoom, &zoomIn, &viewport}) addAndMakeVisible(child);
        setSize(640, 900);
        startTimerHz(30);
    }
    void paint(Graphics& g) override {
        g.fillAll(theme::panel);
        g.setColour(Colour(0xff2c2c2c));
        g.drawHorizontalLine(43, 0.f, float(getWidth()));
    }
    void resized() override {
        auto header = getLocalBounds().removeFromTop(44).reduced(12, 8);
        zoomIn.setBounds(header.removeFromRight(28));
        header.removeFromRight(6);
        zoom.setBounds(header.removeFromRight(120));
        header.removeFromRight(6);
        zoomOut.setBounds(header.removeFromRight(28));
        title.setBounds(header);
        viewport.setBounds(getLocalBounds().withTrimmedTop(44));
        layoutSheets();
    }

  private:
    Session& session;
    const ID& selectedTrack;
    std::function<void(String)> error;
    Label title;
    TextButton zoomOut{String::fromUTF8("−")}, zoomIn{"+"};
    Slider zoom;
    Viewport viewport;
    MIDIStaffCanvas sheets;
    ID shownItem;
    uint64_t shownRevision = ~uint64_t{};

    static File zoomFile() {
        return File::getSpecialLocation(File::userApplicationDataDirectory).getChildFile("Hook Developer/CatLive/sheet-music-zoom.txt");
    }
    void layoutSheets() {
        sheets.setZoom(float(zoom.getValue()));
        sheets.fit(std::max(1, viewport.getWidth() - viewport.getScrollBarThickness()), viewport.getHeight());
        updateCursor(false);
    }
    double cursorTime() const {
        const auto state = session.presentationTransport();
        return state.playing || state.paused ? state.position : state.editPosition;
    }
    /// The item under the cursor, else the next one after it, else the last one before it.
    void refreshScore() {
        const auto* song = session.song();
        const jaras::Track* track = nullptr;
        const jaras::AudioClip* item = nullptr;
        const double cursor = cursorTime();
        if (song)
            for (const auto& candidate : song->tracks) if (candidate.id == selectedTrack) {
                track = &candidate;
                const jaras::AudioClip *current = nullptr, *next = nullptr, *last = nullptr;
                for (const auto& clip : candidate.clips) {
                    if (!clip.midi || clip.duration <= 0) continue;
                    if (clip.startTime <= cursor && cursor < clip.startTime + clip.duration && (!current || clip.startTime >= current->startTime)) current = &clip;
                    if (clip.startTime >= cursor && (!next || clip.startTime < next->startTime)) next = &clip;
                    if (!last || clip.startTime > last->startTime) last = &clip;
                }
                item = current ? current : next ? next : last;
                break;
            }
        title.setText(track ? text(track->name) : String::fromUTF8("—"), dontSendNotification);
        const ID id = item ? item->id : ID{};
        if (id == shownItem && session.revision == shownRevision) return;
        shownItem = id;
        shownRevision = session.revision;
        sheets.setScore(song, track, item, 0);
        layoutSheets();
    }
    void updateCursor(bool follow) {
        sheets.setCursor(cursorTime());
        if (!follow || !session.transport().playing) return;
        // During playback the sheets scroll with the cursor.
        if (const auto sheet = sheets.cursorSheet()) {
            const auto visible = viewport.getViewArea();
            if (!visible.contains(*sheet))
                viewport.setViewPosition(std::max(0, sheet->getX() - 24), std::max(0, sheet->getY() - 24));
        }
    }
    void timerCallback() override {
        refreshScore();
        updateCursor(true);
    }
};
} // namespace catlive
