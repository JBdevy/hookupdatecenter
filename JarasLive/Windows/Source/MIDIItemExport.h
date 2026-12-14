#pragma once
#include "MIDIPlayback.h"
#include "Localization.h"
#include "../../Core/Notation/SheetMusicPDF.hpp"
namespace catlive {
inline void exportMIDIItem(const jaras::AudioClip &source, const File &destination) {
    if(!source.midi)throw std::runtime_error("Expected a MIDI item.");
    auto clip=source;clip.muted=false;clip.gain=1;clip.fadeIn=0;clip.fadeOut=0;
    jaras::Track track;track.clips={clip};
    const double bpm=clip.midi->sourceBPM, ticksPerSecond=960*bpm/60;
    MidiMessageSequence sequence;
    sequence.addEvent(MidiMessage::tempoMetaEvent(roundToInt(60000000/bpm)));
    sequence.addEvent(MidiMessage::textMetaEvent(3,text(clip.name)));
    for(const auto &note:playbackNotes(track,nullptr,true)) {
        auto on=MidiMessage::noteOn(note.channel,note.pitch,(uint8)note.velocity);
        auto off=MidiMessage::noteOff(note.channel,note.pitch);
        on.setTimeStamp(std::round((note.start-clip.startTime)*ticksPerSecond));
        off.setTimeStamp(std::max(on.getTimeStamp()+1,std::round((note.end-clip.startTime)*ticksPerSecond)));
        sequence.addEvent(on);sequence.addEvent(off);
    }
    sequence.updateMatchedPairs();
    auto end=MidiMessage::endOfTrack();end.setTimeStamp(std::max(sequence.getEndTime(),std::round(clip.duration*ticksPerSecond)));sequence.addEvent(end);
    MidiFile file;file.setTicksPerQuarterNote(960);file.addTrack(sequence);
    MemoryOutputStream encoded;
    if(!file.writeTo(encoded,0)||!destination.replaceWithData(encoded.getData(),encoded.getDataSize()))
        throw std::runtime_error("Unable to export MIDI file.");
}
// Clefs come from the system's music symbols font, with y flipped to font units.
inline bool sheetMusicGlyph(char32_t codepoint, std::vector<catlive::notation::PathOp> &ops) {
    using catlive::notation::PathOp;
    GlyphArrangement glyphs;
    glyphs.addLineOfText(Font(FontOptions("Segoe UI Symbol", 100.0f, Font::plain)), String::charToString((juce_wchar)codepoint), 0, 0);
    if (glyphs.getNumGlyphs() == 0 || glyphs.getGlyph(0).isWhitespace()) return false;
    Path path; glyphs.createPath(path);
    float cx = 0, cy = 0, sx = 0, sy = 0;
    for (Path::Iterator it(path); it.next();) {
        PathOp op;
        switch (it.elementType) {
        case Path::Iterator::startNewSubPath: op.kind = PathOp::move; op.x1 = it.x1; op.y1 = -it.y1; cx = sx = it.x1; cy = sy = it.y1; break;
        case Path::Iterator::lineTo: op.kind = PathOp::line; op.x1 = it.x1; op.y1 = -it.y1; cx = it.x1; cy = it.y1; break;
        case Path::Iterator::quadraticTo:
            op.kind = PathOp::curve;
            op.x1 = cx + 2.0 / 3 * (it.x1 - cx); op.y1 = -(cy + 2.0 / 3 * (it.y1 - cy));
            op.x2 = it.x2 + 2.0 / 3 * (it.x1 - it.x2); op.y2 = -(it.y2 + 2.0 / 3 * (it.y1 - it.y2));
            op.x3 = it.x2; op.y3 = -it.y2; cx = it.x2; cy = it.y2; break;
        case Path::Iterator::cubicTo:
            op.kind = PathOp::curve; op.x1 = it.x1; op.y1 = -it.y1; op.x2 = it.x2; op.y2 = -it.y2; op.x3 = it.x3; op.y3 = -it.y3;
            cx = it.x3; cy = it.y3; break;
        case Path::Iterator::closePath: op.kind = PathOp::close; cx = sx; cy = sy; break;
        default: continue;
        }
        ops.push_back(op);
    }
    return !ops.empty();
}
inline void exportSheetMusicItem(const jaras::AudioClip &source, const jaras::Song *song, const File &destination) {
    if(!source.midi)throw std::runtime_error("Expected a MIDI item.");
    auto clip=source;clip.muted=false;clip.gain=1;
    jaras::Track track;track.clips={clip};
    const double quarters=clip.midi->sourceBPM/60;
    std::vector<catlive::notation::Note> notes;
    for(const auto &note:playbackNotes(track,nullptr,true))
        notes.push_back({std::max(0.0,(note.start-clip.startTime)*quarters),std::max(0.0,(note.end-note.start)*quarters),note.pitch});
    if(notes.empty())throw std::runtime_error(localization::translate("This MIDI item has no notes").toStdString());
    catlive::notation::Options options;
    options.title=clip.name;options.tempo=clip.midi->sourceBPM;
    if(song){options.numerator=song->beatsPerBar;options.denominator=song->beatUnit;}
    const auto pdf=catlive::notation::sheetMusicPDF(std::move(notes),options,sheetMusicGlyph);
    if(pdf.empty()||!destination.replaceWithData(pdf.data(),pdf.size()))
        throw std::runtime_error(localization::translate("Could not create the sheet music").toStdString());
}
}
