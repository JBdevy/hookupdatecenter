#pragma once
#include "Sampling.h"

namespace bronze
{
enum class Output { wav, sf2, both };
juce::File exportSession(const Session&, const juce::File& folder, const juce::String& name,
                         Output, int bits, const Progress&, const Cancel&);
}
