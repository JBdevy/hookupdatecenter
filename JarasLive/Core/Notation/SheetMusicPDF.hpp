#pragma once
// MIDI item -> sheet music PDF. Shared by macOS, iPadOS and Windows.
// Quantizes to sixteenths, spells pitches in the detected key, lays out
// treble/bass (grand staff when needed) and writes a self-contained PDF.
// Clefs come from a platform font through GlyphOutline; everything else
// (noteheads, stems, beams, rests, accidentals, ties) is drawn here.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <functional>
#include <map>
#include <string>
#include <vector>

namespace catlive::notation {

struct Note {
    double start = 0, length = 0; // quarter notes from the item start
    int pitch = 60;
};
struct Options {
    std::string title;
    double tempo = 120;
    int numerator = 4, denominator = 4;
};
struct PathOp {
    enum Kind { move, line, curve, close } kind = move;
    double x1 = 0, y1 = 0, x2 = 0, y2 = 0, x3 = 0, y3 = 0; // font units, y up
};
using GlyphOutline = std::function<bool(char32_t, std::vector<PathOp> &)>;

namespace detail {

inline std::string number(double value) {
    if (!std::isfinite(value)) value = 0;
    const long long scaled = std::llround(value * 100);
    const bool negative = scaled < 0;
    const unsigned long long magnitude = static_cast<unsigned long long>(negative ? -scaled : scaled);
    std::string text = std::to_string(magnitude / 100);
    const unsigned fraction = unsigned(magnitude % 100);
    if (fraction) {
        text += '.';
        text += char('0' + fraction / 10);
        if (fraction % 10) text += char('0' + fraction % 10);
    }
    return negative && magnitude ? "-" + text : text;
}

// UTF-8 to PDF WinAnsiEncoding (Latin-1 range); other characters become '?'.
inline std::string winAnsi(const std::string &text) {
    std::string result;
    for (size_t i = 0; i < text.size();) {
        const unsigned char c = static_cast<unsigned char>(text[i]);
        char32_t cp = 0; size_t length = 1;
        if (c < 0x80) cp = c;
        else if ((c >> 5) == 6 && i + 1 < text.size()) { cp = ((c & 31u) << 6) | (text[i + 1] & 63u); length = 2; }
        else if ((c >> 4) == 14 && i + 2 < text.size()) { cp = ((c & 15u) << 12) | ((text[i + 1] & 63u) << 6) | (text[i + 2] & 63u); length = 3; }
        else if ((c >> 3) == 30 && i + 3 < text.size()) { cp = 0x10000; length = 4; }
        i += length;
        static const std::pair<char32_t, unsigned char> extra[] = {
            {0x20AC, 0x80}, {0x2026, 0x85}, {0x2018, 0x91}, {0x2019, 0x92}, {0x201C, 0x93}, {0x201D, 0x94},
            {0x2022, 0x95}, {0x2013, 0x96}, {0x2014, 0x97}};
        if (cp < 128 || (cp >= 160 && cp < 256)) { result += char(cp); continue; }
        char mapped = '?';
        for (const auto &entry : extra) if (entry.first == cp) mapped = char(entry.second);
        result += mapped;
    }
    return result;
}

// Helvetica advance widths (1/1000 em) for ASCII 32..126.
inline double helveticaWidth(unsigned char c) {
    static const short widths[95] = {
        278,278,355,556,556,889,667,191,333,333,389,584,278,333,278,278,556,556,556,556,556,556,556,556,556,556,
        278,278,584,584,584,556,1015,667,667,722,722,667,611,778,722,278,500,667,556,833,722,778,667,778,722,667,
        611,722,667,944,667,667,611,278,278,278,469,556,333,556,556,500,556,556,278,556,556,222,222,500,222,833,
        556,556,556,556,333,500,278,556,500,722,500,500,500,334,260,334,584};
    if (c >= 32 && c <= 126) return widths[c - 32];
    return 556;
}

class Painter {
public:
    double pageWidth = 595.28, pageHeight = 841.89;
    std::string content;
    void line(double x1, double y1, double x2, double y2, double width) {
        content += number(width) + " w 1 J " + point(x1, y1) + " m " + point(x2, y2) + " l S\n";
    }
    void rectangle(double x, double y, double w, double h) {
        content += number(x) + " " + number(pageHeight - y - h) + " " + number(w) + " " + number(h) + " re f\n";
    }
    void moveTo(double x, double y) { content += point(x, y) + " m "; }
    void lineTo(double x, double y) { content += point(x, y) + " l "; }
    void curveTo(double x1, double y1, double x2, double y2, double x3, double y3) {
        content += point(x1, y1) + " " + point(x2, y2) + " " + point(x3, y3) + " c ";
    }
    void close() { content += "h "; }
    void fill(bool evenOdd = false) { content += evenOdd ? "f*\n" : "f\n"; }
    void ellipse(double cx, double cy, double rx, double ry, double degrees) {
        const double k = 0.5522847498, a = degrees * 3.14159265358979323846 / 180, c = std::cos(a), s = std::sin(a);
        const auto at = [&](double u, double v) { return std::pair<double, double>{cx + u * c - v * s, cy + u * s + v * c}; };
        const double pts[13][2] = {{rx,0},{rx,k*ry},{k*rx,ry},{0,ry},{-k*rx,ry},{-rx,k*ry},{-rx,0},
                                   {-rx,-k*ry},{-k*rx,-ry},{0,-ry},{k*rx,-ry},{rx,-k*ry},{rx,0}};
        auto p = at(pts[0][0], pts[0][1]); moveTo(p.first, p.second);
        for (int i = 1; i < 13; i += 3) {
            auto a1 = at(pts[i][0], pts[i][1]), a2 = at(pts[i + 1][0], pts[i + 1][1]), a3 = at(pts[i + 2][0], pts[i + 2][1]);
            curveTo(a1.first, a1.second, a2.first, a2.second, a3.first, a3.second);
        }
        close();
    }
    void polygon(const std::vector<std::pair<double, double>> &points) {
        if (points.empty()) return;
        moveTo(points[0].first, points[0].second);
        for (size_t i = 1; i < points.size(); ++i) lineTo(points[i].first, points[i].second);
        close(); fill();
    }
    void thickLine(double x1, double y1, double x2, double y2, double thickness) { // vertical thickness, for beams and bars
        polygon({{x1, y1 - thickness / 2}, {x2, y2 - thickness / 2}, {x2, y2 + thickness / 2}, {x1, y1 + thickness / 2}});
    }
    static double textWidth(const std::string &text, double size, bool bold) {
        double width = 0;
        for (unsigned char c : winAnsi(text)) width += helveticaWidth(c);
        return width * size / 1000 * (bold ? 1.06 : 1);
    }
    // align: 0 left, 1 center, 2 right; y is the baseline.
    void text(const std::string &value, double x, double y, double size, bool bold, int align = 0) {
        const double width = textWidth(value, size, bold);
        if (align == 1) x -= width / 2; else if (align == 2) x -= width;
        std::string escaped;
        for (char c : winAnsi(value)) { if (c == '(' || c == ')' || c == '\\') escaped += '\\'; escaped += c; }
        content += "BT /" + std::string(bold ? "F2 " : "F1 ") + number(size) + " Tf " + point(x, y) + " Td (" + escaped + ") Tj ET\n";
    }
    // Scales the outline's bounding box to the given height; (x, top) is its top-left.
    bool glyph(const std::vector<PathOp> &outline, double x, double top, double height) {
        double minX = 1e300, maxX = -1e300, minY = 1e300, maxY = -1e300;
        const auto include = [&](double px, double py) { minX = std::min(minX, px); maxX = std::max(maxX, px); minY = std::min(minY, py); maxY = std::max(maxY, py); };
        for (const auto &op : outline) {
            if (op.kind == PathOp::close) continue;
            include(op.x1, op.y1);
            if (op.kind == PathOp::curve) { include(op.x2, op.y2); include(op.x3, op.y3); }
        }
        if (!(maxY > minY) || !(maxX > minX)) return false;
        const double scale = height / (maxY - minY);
        const auto px = [&](double v) { return x + (v - minX) * scale; };
        const auto py = [&](double v) { return top + (maxY - v) * scale; };
        for (const auto &op : outline) {
            switch (op.kind) {
            case PathOp::move: moveTo(px(op.x1), py(op.y1)); break;
            case PathOp::line: lineTo(px(op.x1), py(op.y1)); break;
            case PathOp::curve: curveTo(px(op.x1), py(op.y1), px(op.x2), py(op.y2), px(op.x3), py(op.y3)); break;
            case PathOp::close: close(); break;
            }
        }
        fill();
        return true;
    }
    static double glyphAspect(const std::vector<PathOp> &outline) {
        double minX = 1e300, maxX = -1e300, minY = 1e300, maxY = -1e300;
        for (const auto &op : outline) {
            if (op.kind == PathOp::close) continue;
            minX = std::min(minX, op.x1); maxX = std::max(maxX, op.x1); minY = std::min(minY, op.y1); maxY = std::max(maxY, op.y1);
        }
        return maxY > minY ? (maxX - minX) / (maxY - minY) : 0;
    }
private:
    std::string point(double x, double y) const { return number(x) + " " + number(pageHeight - y); }
};

inline std::string writePDF(const std::vector<std::string> &pages, double width, double height) {
    std::string out = "%PDF-1.4\n%\xE2\xE3\xCF\xD3\n";
    std::vector<size_t> offsets;
    const auto object = [&](const std::string &body) { offsets.push_back(out.size()); out += std::to_string(offsets.size()) + " 0 obj\n" + body + "\nendobj\n"; };
    const size_t pageCount = pages.size();
    // 1 catalog, 2 pages, 3 Helvetica, 4 Helvetica-Bold, then page + content pairs.
    object("<< /Type /Catalog /Pages 2 0 R >>");
    std::string kids;
    for (size_t i = 0; i < pageCount; ++i) kids += std::to_string(5 + i * 2) + " 0 R ";
    object("<< /Type /Pages /Kids [" + kids + "] /Count " + std::to_string(pageCount) + " >>");
    object("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>");
    object("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>");
    for (size_t i = 0; i < pageCount; ++i) {
        object("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 " + number(width) + " " + number(height) +
               "] /Resources << /Font << /F1 3 0 R /F2 4 0 R >> >> /Contents " + std::to_string(6 + i * 2) + " 0 R >>");
        object("<< /Length " + std::to_string(pages[i].size()) + " >>\nstream\n" + pages[i] + "\nendstream");
    }
    const size_t xref = out.size();
    out += "xref\n0 " + std::to_string(offsets.size() + 1) + "\n0000000000 65535 f \n";
    for (size_t offset : offsets) {
        std::string value = std::to_string(offset);
        out += std::string(10 - std::min<size_t>(10, value.size()), '0') + value + " 00000 n \n";
    }
    out += "trailer\n<< /Size " + std::to_string(offsets.size() + 1) + " /Root 1 0 R >>\nstartxref\n" + std::to_string(xref) + "\n%%EOF\n";
    return out;
}

// ---- Music model -------------------------------------------------------

struct Spelled { int letter = 0, alter = 0, octave = 4; int step() const { return letter + 7 * octave; } };
constexpr int naturalPitch[7] = {0, 2, 4, 5, 7, 9, 11}; // C D E F G A B

inline int keyAlter(int fifths, int letter) {
    static const int sharpOrder[7] = {3, 0, 4, 1, 5, 2, 6}; // F C G D A E B
    static const int flatOrder[7] = {6, 2, 5, 1, 4, 0, 3};  // B E A D G C F
    for (int i = 0; i < std::abs(fifths) && i < 7; ++i)
        if ((fifths > 0 ? sharpOrder : flatOrder)[i] == letter) return fifths > 0 ? 1 : -1;
    return 0;
}
inline Spelled spell(int pitch, int fifths) {
    const int pc = ((pitch % 12) + 12) % 12;
    const auto make = [&](int letter, int alter) {
        Spelled s; s.letter = letter; s.alter = alter;
        s.octave = (pitch - alter - naturalPitch[letter]) / 12 - 1;
        return s;
    };
    for (int letter = 0; letter < 7; ++letter)
        if (((naturalPitch[letter] + keyAlter(fifths, letter)) % 12 + 12) % 12 == pc) return make(letter, keyAlter(fifths, letter));
    const int direction = fifths < 0 ? -1 : 1;
    for (int letter = 0; letter < 7; ++letter) {
        const int alter = keyAlter(fifths, letter) + direction;
        if (std::abs(alter) <= 1 && ((naturalPitch[letter] + alter) % 12 + 12) % 12 == pc) return make(letter, alter);
    }
    for (int alter : {0, 1, -1})
        for (int letter = 0; letter < 7; ++letter)
            if (((naturalPitch[letter] + alter) % 12 + 12) % 12 == pc) return make(letter, alter);
    return make(0, 0);
}
inline int detectKey(const std::vector<Note> &notes) {
    double weight[12] = {};
    for (const auto &note : notes) weight[((note.pitch % 12) + 12) % 12] += std::max(0.25, note.length);
    int best = 0; double bestCost = 1e300;
    for (int fifths = -6; fifths <= 6; ++fifths) {
        const int tonic = ((fifths * 7) % 12 + 12) % 12;
        bool inScale[12] = {};
        for (int degree : {0, 2, 4, 5, 7, 9, 11}) inScale[(tonic + degree) % 12] = true;
        double cost = 0;
        for (int pc = 0; pc < 12; ++pc) if (!inScale[pc]) cost += weight[pc];
        cost += std::abs(fifths) * 0.01; // prefer simpler signatures on ties
        if (cost < bestCost) { bestCost = cost; best = fifths; }
    }
    return best;
}

struct Head { int pitch = 60; Spelled spelled; int accidental = 2; /* -1 flat 0 natural 1 sharp, 2 none */ bool tieNext = false; int x = 0; };
struct Event {
    int position = 0, ticks = 0, base = 0; // sixteenths; base: undotted value
    int dots = 0;
    bool rest = true, wholeBar = false;
    std::vector<Head> heads;
    // layout
    double x = 0, stemX = 0, stemEnd = 0; bool stemUp = true, beamed = false;
};
struct Staff { bool treble = true; std::vector<Event> events; };
struct Measure { std::vector<Staff> staves; std::vector<int> positions; double natural = 0; };

inline std::vector<std::pair<int, int>> decompose(int position, int length) {
    static const int values[8] = {16, 12, 8, 6, 4, 3, 2, 1};
    std::vector<std::pair<int, int>> pieces;
    while (length > 0) {
        for (int value : values) {
            const int align = value >= 8 ? 4 : value >= 4 ? 2 : 1;
            if (value <= length && position % align == 0) { pieces.emplace_back(position, value); position += value; length -= value; break; }
        }
    }
    return pieces;
}
inline void valueOf(int ticks, int &base, int &dots) {
    switch (ticks) {
    case 12: base = 8; dots = 1; return;
    case 6: base = 4; dots = 1; return;
    case 3: base = 2; dots = 1; return;
    default: base = ticks; dots = 0; return;
    }
}

} // namespace detail

inline std::string sheetMusicPDF(std::vector<Note> input, const Options &options, const GlyphOutline &outline) {
    using namespace detail;
    int numerator = std::clamp(options.numerator, 1, 32), denominator = options.denominator;
    if (denominator != 1 && denominator != 2 && denominator != 4 && denominator != 8 && denominator != 16) { numerator = 4; denominator = 4; }
    const int barTicks = std::max(1, numerator * 16 / denominator);
    const int beatTicks = (denominator == 8 && numerator % 3 == 0 && numerator > 3) ? 6 : std::max(1, 16 / denominator);

    struct Quantized { int start, end, pitch; };
    std::vector<Quantized> notes;
    for (const auto &note : input) {
        if (!std::isfinite(note.start) || !std::isfinite(note.length) || note.length <= 0) continue;
        const int start = int(std::llround(std::max(0.0, note.start) * 4));
        int end = int(std::llround((std::max(0.0, note.start) + note.length) * 4));
        if (end <= start) end = start + 1;
        notes.push_back({start, end, std::clamp(note.pitch, 0, 127)});
    }
    std::sort(notes.begin(), notes.end(), [](const Quantized &a, const Quantized &b) { return a.start != b.start ? a.start < b.start : a.pitch < b.pitch; });
    // Overlapping copies of one pitch would draw twice: keep the longer one.
    std::vector<Quantized> unique;
    for (const auto &note : notes) {
        auto found = std::find_if(unique.begin(), unique.end(), [&](const Quantized &n) { return n.pitch == note.pitch && n.start == note.start; });
        if (found != unique.end()) found->end = std::max(found->end, note.end); else unique.push_back(note);
    }
    notes.swap(unique);
    std::vector<Note> forKey; for (const auto &n : notes) forKey.push_back({n.start / 4.0, (n.end - n.start) / 4.0, n.pitch});
    const int fifths = detectKey(forKey);

    bool low = false, high = false;
    for (const auto &n : notes) (n.pitch < 60 ? low : high) = true;
    std::vector<bool> clefs;
    if (low && high) clefs = {true, false}; else if (low) clefs = {false}; else clefs = {true};

    int lastTick = 0; for (const auto &n : notes) lastTick = std::max(lastTick, n.end);
    const int measureCount = std::max(1, (lastTick + barTicks - 1) / barTicks);

    std::vector<Measure> measures(static_cast<size_t>(measureCount));
    for (size_t staffIndex = 0; staffIndex < clefs.size(); ++staffIndex) {
        const bool treble = clefs[staffIndex];
        std::vector<Quantized> staffNotes;
        for (const auto &n : notes) if (clefs.size() == 1 || (treble ? n.pitch >= 60 : n.pitch < 60)) staffNotes.push_back(n);
        for (int m = 0; m < measureCount; ++m) {
            Staff staff; staff.treble = treble;
            const int barStart = m * barTicks, barEnd = barStart + barTicks;
            std::vector<int> bounds{barStart, barEnd};
            for (const auto &n : staffNotes) {
                if (n.start > barStart && n.start < barEnd) bounds.push_back(n.start);
                if (n.end > barStart && n.end < barEnd) bounds.push_back(n.end);
            }
            std::sort(bounds.begin(), bounds.end()); bounds.erase(std::unique(bounds.begin(), bounds.end()), bounds.end());
            std::map<int, int> alterations; // staff step -> displayed alteration in this bar
            for (size_t b = 0; b + 1 < bounds.size(); ++b) {
                const int a = bounds[b], z = bounds[b + 1];
                std::vector<Quantized> sounding;
                for (const auto &n : staffNotes) if (n.start <= a && n.end >= z) sounding.push_back(n);
                const auto pieces = decompose(a - barStart, z - a);
                for (size_t p = 0; p < pieces.size(); ++p) {
                    Event event; event.position = pieces[p].first; event.ticks = pieces[p].second;
                    valueOf(event.ticks, event.base, event.dots);
                    event.rest = sounding.empty();
                    for (const auto &n : sounding) {
                        Head head; head.pitch = n.pitch; head.spelled = spell(n.pitch, fifths);
                        const bool continuation = n.start < a || p > 0;
                        const int step = head.spelled.step();
                        const int current = alterations.count(step) ? alterations[step] : keyAlter(fifths, head.spelled.letter);
                        if (head.spelled.alter != current && !continuation) head.accidental = head.spelled.alter;
                        alterations[step] = head.spelled.alter;
                        head.tieNext = p + 1 < pieces.size() || n.end > z;
                        event.heads.push_back(head);
                    }
                    std::sort(event.heads.begin(), event.heads.end(), [](const Head &x, const Head &y) { return x.spelled.step() < y.spelled.step(); });
                    staff.events.push_back(event);
                }
            }
            if (staff.events.size() == 1 && staff.events[0].rest) { staff.events[0].wholeBar = true; }
            else if (std::all_of(staff.events.begin(), staff.events.end(), [](const Event &e) { return e.rest; })) {
                Event rest; rest.ticks = barTicks; rest.wholeBar = true; staff.events = {rest};
            }
            measures[size_t(m)].staves.push_back(std::move(staff));
        }
    }

    // ---- Layout ----
    Painter painter;
    const double s = 6.2;                   // staff space
    const double margin = 48, usable = painter.pageWidth - margin * 2;
    const double staffGap = clefs.size() > 1 ? 7 * s : 0, systemGap = 7.5 * s;
    const double systemHeight = clefs.size() * 4 * s + staffGap;
    const auto spacing = [&](int ticks) { return s * (1.6 + 1.25 * std::log2(double(std::max(1, ticks)) + 1)); };
    for (auto &measure : measures) {
        std::vector<int> positions;
        for (auto &staff : measure.staves) for (auto &event : staff.events) positions.push_back(event.position);
        std::sort(positions.begin(), positions.end()); positions.erase(std::unique(positions.begin(), positions.end()), positions.end());
        measure.positions = positions;
        double width = 1.4 * s;
        for (size_t i = 0; i < positions.size(); ++i) width += spacing((i + 1 < positions.size() ? positions[i + 1] : barTicks) - positions[i]);
        bool accidentals = false;
        for (auto &staff : measure.staves) for (auto &e : staff.events) for (auto &h : e.heads) accidentals |= h.accidental != 2;
        measure.natural = width + (accidentals ? 0.8 * s : 0);
    }
    const double clefWidth = 3.6 * s, keyWidth = std::abs(fifths) * 1.05 * s, timeWidth = 2.8 * s;

    struct System { int first = 0, count = 0; double top = 0; int page = 0; };
    std::vector<System> systems;
    {
        int m = 0;
        while (m < measureCount) {
            const double header = clefWidth + keyWidth + (systems.empty() ? timeWidth : 0) + s;
            double width = 0; int count = 0;
            while (m + count < measureCount && (count == 0 || width + measures[size_t(m + count)].natural <= usable - header)) { width += measures[size_t(m + count)].natural; ++count; }
            systems.push_back({m, count});
            m += count;
        }
    }
    const double titleHeight = 70, footer = 40;
    int page = 0; double y = margin + titleHeight;
    for (auto &system : systems) {
        if (y + systemHeight > painter.pageHeight - footer - margin) { ++page; y = margin + 2 * s; }
        system.page = page; system.top = y + 3 * s; y += systemHeight + systemGap;
    }
    const int pageCount = page + 1;

    std::map<char32_t, std::vector<PathOp>> glyphs;
    const auto glyphFor = [&](char32_t cp) -> const std::vector<PathOp> * {
        auto found = glyphs.find(cp);
        if (found == glyphs.end()) {
            std::vector<PathOp> ops;
            if (!outline || !outline(cp, ops)) ops.clear();
            found = glyphs.emplace(cp, std::move(ops)).first;
        }
        return found->second.empty() ? nullptr : &found->second;
    };

    std::vector<std::string> pages(static_cast<size_t>(pageCount));
    for (int p = 0; p < pageCount; ++p) {
        painter.content = "0 g 0 G\n";
        if (p == 0) {
            painter.text(options.title.empty() ? "CatLive" : options.title, painter.pageWidth / 2, margin + 18, 18, true, 1);
            // Tempo mark: a small quarter note followed by "= 120".
            const double tx = margin, ty = margin + 46;
            painter.ellipse(tx + 3, ty - 2, 3.1, 2.2, -20); painter.fill();
            painter.line(tx + 5.8, ty - 2.5, tx + 5.8, ty - 15, 0.8);
            painter.text("= " + std::to_string(int(std::lround(std::clamp(options.tempo, 1.0, 999.0)))), tx + 10, ty, 10, false);
        }
        painter.text(std::to_string(p + 1) + " / " + std::to_string(pageCount), painter.pageWidth / 2, painter.pageHeight - margin / 2, 8, false, 1);

        for (size_t si = 0; si < systems.size(); ++si) {
            const auto &system = systems[si];
            if (system.page != p) continue;
            const bool first = si == 0;
            const double header = clefWidth + keyWidth + (first ? timeWidth : 0) + s;
            double total = 0;
            for (int m = system.first; m < system.first + system.count; ++m) total += measures[size_t(m)].natural;
            const bool last = si + 1 == systems.size();
            double stretch = total > 0 ? (usable - header) / total : 1;
            if (last && stretch > 1.6) stretch = 1;
            const double right = margin + header + total * stretch;
            const auto staffTop = [&](size_t staffIndex) { return system.top + staffIndex * (4 * s + staffGap); };
            const double systemBottom = staffTop(clefs.size() - 1) + 4 * s;

            for (size_t k = 0; k < clefs.size(); ++k) for (int line = 0; line < 5; ++line)
                painter.line(margin, staffTop(k) + line * s, right, staffTop(k) + line * s, 0.55);
            painter.line(margin, system.top, margin, systemBottom, 0.9);
            if (clefs.size() > 1) { // brace
                const double bx = margin - 3, top = system.top, bottom = systemBottom, mid = (top + bottom) / 2;
                painter.moveTo(bx, top);
                painter.curveTo(bx - 5, top + 8, bx + 1, mid - 10, bx - 5, mid);
                painter.curveTo(bx + 1, mid + 10, bx - 5, bottom - 8, bx, bottom);
                painter.curveTo(bx - 7.5, bottom - 8, bx - 1.5, mid + 10, bx - 6.5, mid);
                painter.curveTo(bx - 1.5, mid - 10, bx - 7.5, top + 8, bx, top);
                painter.close(); painter.fill();
            }
            painter.text(std::to_string(system.first + 1), margin, system.top - 1.6 * s, 7, false);

            for (size_t k = 0; k < clefs.size(); ++k) {
                const double top = staffTop(k);
                const bool treble = clefs[k];
                bool drawn = false;
                if (const auto *g = glyphFor(treble ? U'\U0001D11E' : U'\U0001D122'))
                    drawn = treble ? painter.glyph(*g, margin + 0.6 * s, top - 1.6 * s, 7.0 * s)
                                   : painter.glyph(*g, margin + 0.6 * s, top, 3.2 * s);
                if (!drawn) painter.text(treble ? "G" : "F", margin + 0.8 * s, top + (treble ? 3 : 1.4) * s, 3.2 * s, true);
                // Key signature
                static const int sharpSteps[7] = {38, 35, 39, 36, 33, 37, 34}, flatSteps[7] = {34, 37, 33, 36, 32, 35, 31};
                const int middle = treble ? 34 : 22;
                for (int i = 0; i < std::abs(fifths); ++i) {
                    const int step = (fifths > 0 ? sharpSteps : flatSteps)[i] - (treble ? 0 : 14);
                    const double ay = top + 2 * s - (step - middle) * s / 2, ax = margin + clefWidth + i * 1.05 * s + 0.5 * s;
                    if (fifths > 0) {
                        painter.line(ax - 0.22 * s, ay - 1.2 * s, ax - 0.22 * s, ay + 1.3 * s, 0.09 * s);
                        painter.line(ax + 0.22 * s, ay - 1.3 * s, ax + 0.22 * s, ay + 1.2 * s, 0.09 * s);
                        painter.thickLine(ax - 0.5 * s, ay - 0.3 * s, ax + 0.5 * s, ay - 0.55 * s, 0.24 * s);
                        painter.thickLine(ax - 0.5 * s, ay + 0.55 * s, ax + 0.5 * s, ay + 0.3 * s, 0.24 * s);
                    } else {
                        painter.line(ax - 0.3 * s, ay - 1.8 * s, ax - 0.3 * s, ay + 0.5 * s, 0.1 * s);
                        painter.moveTo(ax - 0.3 * s, ay + 0.5 * s);
                        painter.curveTo(ax + 0.6 * s, ay - 0.1 * s, ax + 0.5 * s, ay - 0.9 * s, ax - 0.3 * s, ay - 0.15 * s);
                        painter.curveTo(ax + 0.25 * s, ay - 0.6 * s, ax + 0.25 * s, ay - 0.05 * s, ax - 0.3 * s, ay + 0.3 * s);
                        painter.close(); painter.fill();
                    }
                }
                if (first) {
                    const double tx = margin + clefWidth + keyWidth + 1.2 * s, size = 2.85 * s;
                    painter.text(std::to_string(numerator), tx, top + 2 * s - 0.05 * s, size, true, 1);
                    painter.text(std::to_string(denominator), tx, top + 4 * s - 0.05 * s, size, true, 1);
                }
            }

            double x = margin + header;
            for (int m = system.first; m < system.first + system.count; ++m) {
                auto &measure = measures[size_t(m)];
                const double width = measure.natural * stretch;
                std::map<int, double> positionX;
                double cursor = x + 1.2 * s;
                const double available = width - 1.8 * s;
                double sum = 0;
                std::vector<double> gaps;
                for (size_t i = 0; i < measure.positions.size(); ++i) {
                    const double gap = spacing((i + 1 < measure.positions.size() ? measure.positions[i + 1] : barTicks) - measure.positions[i]);
                    gaps.push_back(gap); sum += gap;
                }
                const double gapScale = sum > 0 ? available / sum : 1;
                for (size_t i = 0; i < measure.positions.size(); ++i) { positionX[measure.positions[i]] = cursor; cursor += gaps[i] * gapScale; }

                for (size_t k = 0; k < measure.staves.size(); ++k) {
                    auto &staff = measure.staves[k];
                    const double top = staffTop(k);
                    const int middle = staff.treble ? 34 : 22;
                    const auto yOf = [&](int step) { return top + 2 * s - (step - middle) * s / 2; };
                    // Stems, beams
                    for (auto &event : staff.events) {
                        event.x = event.wholeBar ? x + width / 2 : positionX[event.position];
                        if (event.rest || event.heads.empty()) continue;
                        double average = 0; for (auto &h : event.heads) average += h.spelled.step();
                        average /= double(event.heads.size());
                        event.stemUp = average < middle;
                    }
                    // Beam groups: consecutive eighths/sixteenths inside one beat.
                    for (size_t i = 0; i < staff.events.size();) {
                        auto &e = staff.events[i];
                        if (e.rest || e.base > 2) { ++i; continue; }
                        const int beat = e.position / beatTicks;
                        size_t j = i + 1;
                        while (j < staff.events.size() && !staff.events[j].rest && staff.events[j].base <= 2 && staff.events[j].position / beatTicks == beat) ++j;
                        if (j - i >= 2) {
                            double average = 0; int count = 0;
                            for (size_t q = i; q < j; ++q) for (auto &h : staff.events[q].heads) { average += h.spelled.step(); ++count; }
                            const bool up = average / count < middle;
                            for (size_t q = i; q < j; ++q) { staff.events[q].stemUp = up; staff.events[q].beamed = true; }
                        }
                        i = j;
                    }
                    for (auto &event : staff.events) {
                        if (event.rest || event.heads.empty()) continue;
                        const double headRight = event.x + 0.62 * s, headLeft = event.x - 0.62 * s;
                        event.stemX = event.stemUp ? headRight - 0.05 * s : headLeft + 0.05 * s;
                        const double nearY = event.stemUp ? yOf(event.heads.back().spelled.step()) : yOf(event.heads.front().spelled.step());
                        double end = event.stemUp ? nearY - 3.5 * s : nearY + 3.5 * s;
                        // Reach the middle line for notes far outside the staff.
                        if (event.stemUp && end > top + 2 * s) end = top + 2 * s;
                        if (!event.stemUp && end < top + 2 * s) end = top + 2 * s;
                        event.stemEnd = end;
                    }
                    // Straight beams: fit a line through the group's stem ends.
                    for (size_t i = 0; i < staff.events.size();) {
                        if (!staff.events[i].beamed) { ++i; continue; }
                        size_t j = i + 1;
                        const int beat = staff.events[i].position / beatTicks;
                        while (j < staff.events.size() && staff.events[j].beamed && staff.events[j].position / beatTicks == beat) ++j;
                        auto &a = staff.events[i], &b = staff.events[j - 1];
                        const bool up = a.stemUp;
                        double y1 = a.stemEnd, y2 = b.stemEnd;
                        const double dx = std::max(1.0, b.stemX - a.stemX);
                        double slope = std::clamp((y2 - y1) / dx, -0.12, 0.12);
                        double shift = 0;
                        for (size_t q = i; q < j; ++q) {
                            auto &e = staff.events[q];
                            const double line = y1 + slope * (e.stemX - a.stemX);
                            const double nearHead = up ? yOf(e.heads.back().spelled.step()) : yOf(e.heads.front().spelled.step());
                            const double need = up ? (nearHead - 2.6 * s) - line : (nearHead + 2.6 * s) - line;
                            if (up) shift = std::min(shift, need); else shift = std::max(shift, need);
                            const double ideal = e.stemEnd - line;
                            if (up) shift = std::min(shift, ideal); else shift = std::max(shift, ideal);
                        }
                        for (size_t q = i; q < j; ++q) { auto &e = staff.events[q]; e.stemEnd = y1 + shift + slope * (e.stemX - a.stemX); }
                        const double thickness = 0.48 * s, direction = up ? 1 : -1;
                        painter.thickLine(a.stemX, a.stemEnd + direction * thickness / 2, b.stemX, b.stemEnd + direction * thickness / 2, thickness);
                        for (size_t q = i; q < j; ++q) {
                            auto &e = staff.events[q];
                            if (e.base != 1) continue;
                            const double offset = direction * (thickness / 2 + 0.75 * s);
                            const auto beamY = [&](double px) { return a.stemEnd + slope * (px - a.stemX) + offset; };
                            const bool nextSixteenth = q + 1 < j && staff.events[q + 1].base == 1;
                            const bool previousSixteenth = q > i && staff.events[q - 1].base == 1;
                            if (nextSixteenth) painter.thickLine(e.stemX, beamY(e.stemX), staff.events[q + 1].stemX, beamY(staff.events[q + 1].stemX), thickness);
                            else if (!previousSixteenth) {
                                const double stub = q + 1 < j ? 1.1 * s : -1.1 * s;
                                painter.thickLine(e.stemX, beamY(e.stemX), e.stemX + stub, beamY(e.stemX + stub), thickness);
                            }
                        }
                        i = j;
                    }
                    // Heads, stems, flags, accidentals, dots, ledger lines, ties
                    for (size_t index = 0; index < staff.events.size(); ++index) {
                        auto &event = staff.events[index];
                        if (event.rest) {
                            const double rx = event.x;
                            if (event.wholeBar || event.base == 16) painter.rectangle(rx - 0.6 * s, top + s, 1.2 * s, 0.5 * s);
                            else if (event.base == 8) painter.rectangle(rx - 0.6 * s, top + 1.5 * s, 1.2 * s, 0.5 * s);
                            else if (event.base == 4) {
                                const double cy = top + 2 * s;
                                painter.line(rx - 0.35 * s, cy - 1.5 * s, rx + 0.3 * s, cy - 0.75 * s, 0.16 * s);
                                painter.line(rx + 0.3 * s, cy - 0.75 * s, rx - 0.25 * s, cy - 0.05 * s, 0.42 * s);
                                painter.line(rx - 0.25 * s, cy - 0.05 * s, rx + 0.35 * s, cy + 0.65 * s, 0.16 * s);
                                painter.moveTo(rx + 0.35 * s, cy + 0.65 * s);
                                painter.curveTo(rx - 0.4 * s, cy + 0.35 * s, rx - 0.6 * s, cy + 1.1 * s, rx - 0.05 * s, cy + 1.5 * s);
                                painter.curveTo(rx - 0.35 * s, cy + 1.05 * s, rx - 0.15 * s, cy + 0.6 * s, rx + 0.35 * s, cy + 0.65 * s);
                                painter.close(); painter.fill();
                            } else {
                                const int flags = event.base == 2 ? 1 : 2;
                                const double cy = top + 2 * s;
                                painter.line(rx + 0.55 * s, cy - 0.9 * s, rx - 0.1 * s, cy + (flags == 1 ? 1.1 : 2.1) * s, 0.13 * s);
                                for (int f = 0; f < flags; ++f) {
                                    const double fy = cy - 0.75 * s + f * 1.0 * s, fx = rx + 0.55 * s - f * 0.32 * s;
                                    painter.ellipse(fx - 0.75 * s, fy - 0.05 * s, 0.27 * s, 0.27 * s, 0); painter.fill();
                                    painter.moveTo(fx - 0.75 * s, fy + 0.2 * s);
                                    painter.curveTo(fx - 0.4 * s, fy + 0.35 * s, fx - 0.1 * s, fy + 0.1 * s, fx, fy - 0.15 * s);
                                    painter.lineTo(fx, fy); painter.curveTo(fx - 0.2 * s, fy + 0.3 * s, fx - 0.5 * s, fy + 0.45 * s, fx - 0.75 * s, fy + 0.3 * s);
                                    painter.close(); painter.fill();
                                }
                            }
                            if (event.dots && !event.wholeBar) { painter.ellipse(event.x + 1.0 * s, top + 1.5 * s, 0.17 * s, 0.17 * s, 0); painter.fill(); }
                            continue;
                        }
                        // Seconds in a chord sit on the other side of the stem.
                        std::vector<double> headX(event.heads.size(), event.x);
                        for (size_t h = 1; h < event.heads.size(); ++h)
                            if (event.heads[h].spelled.step() - event.heads[h - 1].spelled.step() == 1 && headX[h - 1] == event.x)
                                headX[h] = event.x + (event.stemUp ? 1.18 * s : -1.18 * s);
                        if (!event.stemUp) { // seconds from the top down when stems point down
                            std::fill(headX.begin(), headX.end(), event.x);
                            for (size_t h = event.heads.size(); h-- > 1;)
                                if (event.heads[h].spelled.step() - event.heads[h - 1].spelled.step() == 1 && headX[h] == event.x)
                                    headX[h - 1] = event.x - 1.18 * s;
                        }
                        int accidentalColumn = 0;
                        for (size_t h = event.heads.size(); h-- > 0;) {
                            const auto &head = event.heads[h];
                            const int step = head.spelled.step();
                            const double hy = yOf(step), hx = headX[h];
                            // Ledger lines
                            if (step <= middle - 6) for (int l = middle - 6; l >= step; l -= 2) painter.line(hx - 1.0 * s, yOf(l), hx + 1.0 * s, yOf(l), 0.55);
                            if (step >= middle + 6) for (int l = middle + 6; l <= step; l += 2) painter.line(hx - 1.0 * s, yOf(l), hx + 1.0 * s, yOf(l), 0.55);
                            if (event.base >= 8) {
                                const double rx = event.base == 16 ? 0.78 * s : 0.62 * s, ry = event.base == 16 ? 0.5 * s : 0.44 * s;
                                painter.ellipse(hx, hy, rx, ry, event.base == 16 ? 0 : -20);
                                painter.ellipse(hx, hy, rx * (event.base == 16 ? 0.45 : 0.75), ry * (event.base == 16 ? 0.62 : 0.45), event.base == 16 ? 60 : -25);
                                painter.fill(true);
                            } else { painter.ellipse(hx, hy, 0.62 * s, 0.44 * s, -20); painter.fill(); }
                            if (event.dots) {
                                const double dy = (step - middle) % 2 == 0 ? hy - 0.5 * s : hy;
                                painter.ellipse(event.x + 1.3 * s, dy, 0.17 * s, 0.17 * s, 0); painter.fill();
                            }
                            if (head.accidental != 2) {
                                const double ax = std::min(headX.front(), event.x) - 1.35 * s - accidentalColumn * 1.0 * s;
                                accidentalColumn = (accidentalColumn + 1) % 3;
                                if (head.accidental == 1) {
                                    painter.line(ax - 0.22 * s, hy - 1.2 * s, ax - 0.22 * s, hy + 1.3 * s, 0.09 * s);
                                    painter.line(ax + 0.22 * s, hy - 1.3 * s, ax + 0.22 * s, hy + 1.2 * s, 0.09 * s);
                                    painter.thickLine(ax - 0.5 * s, hy - 0.3 * s, ax + 0.5 * s, hy - 0.55 * s, 0.24 * s);
                                    painter.thickLine(ax - 0.5 * s, hy + 0.55 * s, ax + 0.5 * s, hy + 0.3 * s, 0.24 * s);
                                } else if (head.accidental == -1) {
                                    painter.line(ax - 0.3 * s, hy - 1.8 * s, ax - 0.3 * s, hy + 0.5 * s, 0.1 * s);
                                    painter.moveTo(ax - 0.3 * s, hy + 0.5 * s);
                                    painter.curveTo(ax + 0.6 * s, hy - 0.1 * s, ax + 0.5 * s, hy - 0.9 * s, ax - 0.3 * s, hy - 0.15 * s);
                                    painter.curveTo(ax + 0.25 * s, hy - 0.6 * s, ax + 0.25 * s, hy - 0.05 * s, ax - 0.3 * s, hy + 0.3 * s);
                                    painter.close(); painter.fill();
                                } else {
                                    painter.line(ax - 0.25 * s, hy - 1.3 * s, ax - 0.25 * s, hy + 0.45 * s, 0.09 * s);
                                    painter.line(ax + 0.25 * s, hy - 0.45 * s, ax + 0.25 * s, hy + 1.3 * s, 0.09 * s);
                                    painter.thickLine(ax - 0.25 * s, hy - 0.25 * s, ax + 0.25 * s, hy - 0.45 * s, 0.22 * s);
                                    painter.thickLine(ax - 0.25 * s, hy + 0.45 * s, ax + 0.25 * s, hy + 0.25 * s, 0.22 * s);
                                }
                            }
                            if (head.tieNext) {
                                // Next event of this staff in this measure, else the barline.
                                double toX = x + width - 0.4 * s;
                                if (index + 1 < staff.events.size()) toX = staff.events[index + 1].x - 0.7 * s;
                                else if (m + 1 < system.first + system.count) toX = x + width + 1.0 * s;
                                // A single note curves away from its stem; in a chord the
                                // upper half curves up and the lower half down.
                                const bool tieUp = event.heads.size() > 1 ? h * 2 >= event.heads.size() : !event.stemUp;
                                const double fromX = hx + 0.7 * s, direction = tieUp ? -1 : 1;
                                const double ty = hy + direction * 0.6 * s, bulge = direction * std::min(1.4 * s, 0.35 * s + (toX - fromX) * 0.08);
                                painter.moveTo(fromX, ty);
                                painter.curveTo(fromX + (toX - fromX) * 0.25, ty + bulge, toX - (toX - fromX) * 0.25, ty + bulge, toX, ty);
                                painter.curveTo(toX - (toX - fromX) * 0.25, ty + bulge - direction * 0.28 * s, fromX + (toX - fromX) * 0.25, ty + bulge - direction * 0.28 * s, fromX, ty);
                                painter.close(); painter.fill();
                            }
                        }
                        if (event.base < 16) {
                            const double from = event.stemUp ? yOf(event.heads.front().spelled.step()) : yOf(event.heads.back().spelled.step());
                            painter.line(event.stemX, from, event.stemX, event.stemEnd, 0.12 * s);
                            if (!event.beamed && event.base <= 2) {
                                const int flags = event.base == 2 ? 1 : 2;
                                const double d = event.stemUp ? 1 : -1;
                                for (int f = 0; f < flags; ++f) {
                                    const double fx = event.stemX, fy = event.stemEnd + d * f * 0.85 * s;
                                    painter.moveTo(fx, fy);
                                    painter.curveTo(fx + 0.15 * s, fy + d * 1.0 * s, fx + 1.35 * s, fy + d * 1.3 * s, fx + 0.85 * s, fy + d * 2.7 * s);
                                    painter.curveTo(fx + 1.0 * s, fy + d * 1.7 * s, fx + 0.45 * s, fy + d * 1.45 * s, fx, fy + d * 1.15 * s);
                                    painter.close(); painter.fill();
                                }
                            }
                        }
                    }
                }
                x += width;
                const bool final = m + 1 == measureCount;
                if (final) {
                    painter.line(x - 0.9 * s, system.top, x - 0.9 * s, systemBottom, 0.7);
                    painter.rectangle(x - 0.5 * s, system.top, 0.5 * s, systemBottom - system.top);
                } else painter.line(x, system.top, x, systemBottom, 0.8);
            }
        }
        pages[size_t(p)] = painter.content;
    }
    return writePDF(pages, painter.pageWidth, painter.pageHeight);
}

} // namespace catlive::notation
