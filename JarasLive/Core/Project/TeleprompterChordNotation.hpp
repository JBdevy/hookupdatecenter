#pragma once

#include <algorithm>
#include <array>
#include <string>
#include <string_view>
#include <vector>

namespace jaras::teleprompterChords {
struct Edit {
    size_t start, end;
    std::string text;
};

inline std::vector<Edit> edits(std::string_view text, int semitones, bool unicodeFlats = false) {
    constexpr std::array<int, 7> naturalPitches{9, 11, 0, 2, 4, 5, 7}; // A through G
    constexpr std::array<std::string_view, 12> sharpNames{"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"};
    constexpr std::array<std::string_view, 12> flatNames{"C", "Db", "D", "Eb", "E", "F", "Gb", "G", "Ab", "A", "Bb", "B"};
    constexpr std::string_view sharp = "\xe2\x99\xaf", flat = "\xe2\x99\xad";
    const auto isSpace = [](char c) { return c == ' ' || (c >= '\t' && c <= '\r'); };
    const int shift = semitones % 12;
    struct Note { size_t start, end; int pitch, accidental; bool unicode; };
    std::vector<Note> notes;
    std::vector<Edit> result;
    size_t start = 0, depth = 0;
    bool nested = false;
    for (size_t index = 0; index < text.size(); ++index) {
        if (text[index] == '{') {
            if (depth == 0) { start = index; nested = false; }
            else nested = true;
            ++depth;
            continue;
        }
        if (text[index] != '}' || depth == 0) continue;
        --depth;
        if (depth != 0 || nested) continue;
        notes.clear();
        bool valid = true, sharps = false, flats = false;
        for (size_t cursor = start + 1; cursor < index;) {
            const char root = text[cursor];
            if (isSpace(root)) { ++cursor; continue; }
            if (root < 'A' || root > 'G') { valid = false; break; }
            const size_t first = cursor++;
            int accidental = 0;
            bool unicode = false;
            if (cursor < index) {
                if (text[cursor] == '#' || text[cursor] == 'b')
                    accidental = text[cursor++] == '#' ? 1 : -1;
                else if (const auto symbol = text.substr(cursor, 3); symbol == sharp || symbol == flat) {
                    accidental = symbol == sharp ? 1 : -1;
                    unicode = true;
                    cursor += symbol.size();
                }
            }
            if (cursor < index && !isSpace(text[cursor])) { valid = false; break; }
            sharps |= accidental > 0;
            flats |= accidental < 0;
            notes.push_back({first, cursor, naturalPitches[root - 'A'] + accidental, accidental, unicode});
        }
        if (!valid || notes.empty()) continue;
        result.push_back({start, start + 1, {}});
        for (const auto &note : notes) {
            const auto original = text.substr(note.start, note.end - note.start);
            const bool useFlats = note.accidental != 0 ? note.accidental < 0 : (sharps == flats ? shift < 0 : flats);
            const int pitch = (note.pitch + shift + 24) % 12;
            const auto name = shift == 0 ? original : (useFlats ? flatNames : sharpNames)[pitch];
            if (name.size() == 2 && ((name[1] == 'b' && (note.unicode || unicodeFlats)) || (name[1] == '#' && note.unicode)))
                result.push_back({note.start, note.end, std::string(name.substr(0, 1)) + std::string(name[1] == 'b' ? flat : sharp)});
            else if (name != original)
                result.push_back({note.start, note.end, std::string(name)});
        }
        result.push_back({index, index + 1, {}});
    }
    return result;
}
}
