#pragma once
#include "Sampling.h"

namespace bronze
{
// What an export writes: WAV files, a SoundFont, and an SFZ or a Kontakt
// instrument (NKI, Kontakt 1 format) that map the WAV files.
struct Output
{
    bool wav = true, sf2 = true, sfz = false, nki = false;
};
juce::File exportSession(const Session&, const juce::File& folder, const juce::String& name,
                         Output, int bits, const Progress&, const Cancel&);
}
