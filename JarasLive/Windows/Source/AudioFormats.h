#pragma once
#include <functional>
namespace juce { class AudioFormatManager; class AudioFormatReader; template<class> class AudioBuffer; class File; }
namespace catlive {
// File MP3s use the shared gapless decoder before JUCE's remaining formats.
// Embedded streams retain JUCE support (e.g. the built-in click resource).
bool metersFileReads(const juce::AudioFormatReader&);
juce::AudioFormatReader *openStreamingAudio(juce::AudioFormatManager&, const juce::File&,
                                             const std::function<bool()>& cancelled = {});
bool readStreamingAudio(juce::AudioFormatReader&, juce::AudioBuffer<float>&, long long first,
                        const std::function<bool()>& cancelled);
void registerAudioFormats(juce::AudioFormatManager&);
}
