#include "Export.h"
#include <algorithm>
#include <array>
#include <cstring>
#include <cmath>
#include <limits>
#include <map>
#include <stdexcept>

namespace bronze
{
namespace
{
constexpr size_t guardSamples = 46;

class Riff
{
public:
    explicit Riff(const juce::File& path) : stream(path)
    {
        if (!stream.openedOk())
            fail();
    }

    void bytes(const void* data, size_t size)
    {
        if (!stream.write(data, size))
            fail();
    }

    void u8(int value)
    {
        const auto byte = static_cast<std::uint8_t>(value);
        bytes(&byte, 1);
    }

    void u16(int value)
    {
        const std::uint8_t data[] { static_cast<std::uint8_t>(value),
                                    static_cast<std::uint8_t>(static_cast<unsigned>(value) >> 8) };
        bytes(data, sizeof(data));
    }

    void u32(std::uint32_t value)
    {
        u16(static_cast<int>(value & 0xffff));
        u16(static_cast<int>(value >> 16));
    }

    void fixedName(juce::String name)
    {
        std::array<char, 20> field {};
        name.copyToUTF8(field.data(), field.size());
        bytes(field.data(), field.size());
    }

    void text(const juce::String& value)
    {
        bytes(value.toRawUTF8(), value.getNumBytesAsUTF8() + 1);
        if ((value.getNumBytesAsUTF8() + 1) % 2 != 0)
            u8(0);
    }

    template <typename Write>
    void chunk(const char* tag, Write write)
    {
        bytes(tag, 4);
        const auto lengthPosition = stream.getPosition();
        u32(0);
        write();
        const auto dataSize = stream.getPosition() - lengthPosition - 4;
        if (dataSize > std::numeric_limits<std::uint32_t>::max())
            throw std::runtime_error("O arquivo ultrapassa o tamanho aceito pelo formato de exportação.");
        if ((dataSize & 1) != 0)
            u8(0);
        const auto end = stream.getPosition();
        if (!stream.setPosition(lengthPosition))
            fail();
        u32(static_cast<std::uint32_t>(dataSize));
        if (!stream.setPosition(end))
            fail();
    }

    template <typename Write>
    void list(const char* name, Write write)
    {
        chunk("LIST", [&] { bytes(name, 4); write(); });
    }

    void complete()
    {
        stream.flush();
        if (stream.getStatus().failed())
            fail();
    }

private:
    [[noreturn]] void fail() const
    {
        throw std::runtime_error("Falha ao gravar o arquivo. Confira o espaço livre e as permissões.");
    }

    juce::FileOutputStream stream;
};

juce::String zoneName(const Sample& sample, juce::String prefix, const juce::String& suffix = {}, int maxBytes = 0)
{
    const auto identifiers = "N" + juce::String(sample.note).paddedLeft('0', 3)
        + "_V" + juce::String(sample.velocity).paddedLeft('0', 3) + suffix;
    if (maxBytes > 0)
        while (prefix.isNotEmpty() && prefix.getNumBytesAsUTF8() + identifiers.getNumBytesAsUTF8() + 1 > static_cast<size_t>(maxBytes))
            prefix = prefix.dropLastCharacters(1).trimEnd();
    return prefix.isEmpty() ? identifiers : prefix + "_" + identifiers;
}

void writePcmWord(std::uint8_t*& output, std::uint32_t word, int byteCount)
{
    for (int byte = 0; byte < byteCount; ++byte, word >>= 8)
        *output++ = static_cast<std::uint8_t>(word);
}

int pcm16(int value)
{
    return std::min(32767, (value + 128) >> 8);
}

bool writeWave(const juce::File& destination, const Sample& sample, int rate, int bits, const Cancel& cancelled)
{
    Riff file(destination);
    const auto channels = static_cast<int>(sample.channels.size());
    const int byteCount = bits / 8;
    const int frameBytes = channels * byteCount;
    int cursor = 0;
    file.chunk("RIFF", [&]
    {
        file.bytes("WAVE", 4);
        file.chunk("fmt ", [&]
        {
            file.u16(1);
            file.u16(channels);
            file.u32(rate);
            file.u32(rate * frameBytes);
            file.u16(frameBytes);
            file.u16(bits);
        });
        const bool looped = sample.loop && sample.validLoop(*sample.loop);
        file.chunk("smpl", [&]
        {
            file.u32(0); file.u32(0);
            file.u32(static_cast<std::uint32_t>(std::lround(1.0e9 / rate)));
            file.u32(sample.note); file.u32(0);
            file.u32(0); file.u32(0);
            file.u32(looped ? 1 : 0); file.u32(0);
            if (looped)
            {
                file.u32(0); file.u32(0);
                file.u32(sample.loop->start);
                file.u32(sample.loop->end - 1); // WAV stores an inclusive endpoint.
                file.u32(0); file.u32(0);
            }
        });
        file.chunk("data", [&]
        {
            std::array<std::uint8_t, 16384> interleaved {};
            const int capacity = static_cast<int>(interleaved.size()) / frameBytes;
            for (; cursor < sample.frames() && !cancelled(); cursor += capacity)
            {
                const int length = std::min(capacity, sample.frames() - cursor);
                auto* output = interleaved.data();
                for (int i = 0; i < length; ++i)
                    for (size_t c = 0; c < sample.channels.size(); ++c)
                    {
                        const int value = sample.at(c, cursor + i);
                        writePcmWord(output, static_cast<std::uint32_t>(bits == 16 ? pcm16(value) : value), byteCount);
                    }
                file.bytes(interleaved.data(), static_cast<size_t>(length * frameBytes));
            }
        });
    });
    file.complete();
    return cursor >= sample.frames();
}

bool writeSoundFont(const juce::File& destination, const juce::String& name, const juce::String& prefix,
                    const Session& session, int bits,
                    const Progress& progress, const Cancel& cancelled)
{
    Riff file(destination);
    struct Channel
    {
        const Sample& sample;
        int channel;
        std::uint32_t start;
        bool stereo() const { return sample.channels.size() == 2; }
    };
    std::vector<Channel> channels;
    constexpr std::array<std::uint8_t, guardSamples * 2> guard {};
    std::uint32_t position = 0;
    bool complete = true;
    const auto writeChannel = [&](const Sample& sample, size_t channel, bool leastSignificant)
    {
        const size_t frames = static_cast<size_t>(sample.frames());
        const int byteCount = leastSignificant ? 1 : 2;
        std::array<std::uint8_t, 16384> buffer;
        const size_t capacity = buffer.size() / static_cast<size_t>(byteCount);
        for (size_t start = 0; start < frames; start += capacity)
        {
            const auto length = std::min(capacity, frames - start);
            auto* output = buffer.data();
            for (size_t i = start; i < start + length; ++i)
            {
                const int value = sample.at(channel, static_cast<int>(i));
                const int word = leastSignificant ? value : (bits == 24 ? value >> 8 : pcm16(value));
                writePcmWord(output, static_cast<std::uint32_t>(word), byteCount);
            }
            file.bytes(buffer.data(), length * static_cast<size_t>(byteCount));
        }
        file.bytes(guard.data(), guardSamples * static_cast<size_t>(byteCount));
    };
    file.chunk("RIFF", [&]
    {
        file.bytes("sfbk", 4);
        file.list("INFO", [&]
        {
            file.chunk("ifil", [&] { file.u16(2); file.u16(4); });
            file.chunk("isng", [&] { file.text("EMU8000"); });
            file.chunk("INAM", [&] { file.text(name.substring(0, 70)); });
            file.chunk("ISFT", [&] { file.text("Bronze Converter"); });
        });
        file.list("sdta", [&]
        {
            file.chunk("smpl", [&]
            {
                for (size_t i = 0; i < session.samples.size(); ++i)
                {
                    if (cancelled())
                    {
                        complete = false;
                        return;
                    }
                    const auto& sample = session.samples[i];
                    for (size_t c = 0; c < sample.channels.size(); ++c)
                    {
                        const auto& channel = sample.channels[c];
                        channels.push_back({ sample, static_cast<int>(c), position });
                        writeChannel(sample, c, false);
                        position += static_cast<std::uint32_t>(channel.size() + guardSamples);
                    }
                    progress((bits == 24 ? 2.0f / 3.0f : 1.0f)
                        * static_cast<float>(i + 1) / static_cast<float>(session.samples.size()));
                }
            });
            if (bits == 24 && complete)
                file.chunk("sm24", [&]
                {
                    for (size_t i = 0; i < channels.size(); ++i)
                    {
                        if (cancelled())
                        {
                            complete = false;
                            return;
                        }
                        const auto& channel = channels[i];
                        writeChannel(channel.sample, static_cast<size_t>(channel.channel), true);
                        progress(2.0f / 3.0f + static_cast<float>(i + 1) / (3.0f * static_cast<float>(channels.size())));
                    }
                    if (position % 2 != 0)
                        file.u8(0); // SF2 counts this alignment byte in the sm24 chunk size.
                });
        });
        if (!complete)
            return;

        const auto bagCount = static_cast<int>(channels.size());
        file.list("pdta", [&]
        {
            auto preset = [&](const juce::String& title, int bag)
            {
                file.fixedName(title);
                file.u16(0); file.u16(0); file.u16(bag);
                file.u32(0); file.u32(0); file.u32(0);
            };
            auto gen = [&](int op, int value) { file.u16(op); file.u16(value); };
            auto bag = [&](int generation) { file.u16(generation); file.u16(0); };
            auto endMod = [&] { file.u32(0); file.u32(0); file.u16(0); };

            file.chunk("phdr", [&] { preset(name, 0); preset("EOP", 1); });
            file.chunk("pbag", [&] { bag(0); bag(1); });
            file.chunk("pmod", endMod);
            file.chunk("pgen", [&] { gen(41, 0); gen(0, 0); });
            file.chunk("inst", [&]
            {
                file.fixedName(name); file.u16(0);
                file.fixedName("EOI"); file.u16(bagCount);
            });
            file.chunk("ibag", [&]
            {
                int index = 0;
                for (const auto& channel : channels)
                {
                    bag(index);
                    index += channel.stereo() ? 6 : 5;
                }
                bag(index);
            });
            file.chunk("imod", endMod);
            file.chunk("igen", [&]
            {
                for (int i = 0; i < bagCount; ++i)
                {
                    const auto& channel = channels[static_cast<size_t>(i)];
                    const auto& sample = channel.sample;
                    const bool looped = sample.loop && sample.validLoop(*sample.loop);
                    const int releaseFrames = sample.frames() - (looped ? sample.loop->end : sample.sustain);
                    const auto release = std::max(0.025, static_cast<double>(releaseFrames) / session.rate);
                    gen(43, sample.keyLow | (sample.keyHigh << 8));
                    gen(44, sample.velocityLow | (sample.velocityHigh << 8));
                    if (channel.stereo())
                        gen(17, channel.channel == 0 ? -500 : 500);
                    gen(38, juce::roundToInt(1200.0 * std::log2(release)));
                    gen(54, looped ? 3 : 0);
                    gen(53, i);
                }
                gen(0, 0);
            });
            file.chunk("shdr", [&]
            {
                for (int i = 0; i < bagCount; ++i)
                {
                    const auto& channel = channels[static_cast<size_t>(i)];
                    const auto& sample = channel.sample;
                    const bool looped = sample.loop && sample.validLoop(*sample.loop);
                    const auto suffix = !channel.stereo() ? "" : (channel.channel == 0 ? "_L" : "_R");
                    file.fixedName(zoneName(sample, prefix, suffix, 19));
                    file.u32(channel.start);
                    file.u32(channel.start + sample.frames());
                    file.u32(channel.start + (looped ? sample.loop->start : 8));
                    file.u32(channel.start + (looped ? sample.loop->end : sample.frames() - 8));
                    file.u32(session.rate);
                    file.u8(sample.note); file.u8(0);
                    file.u16(channel.stereo() ? i + (channel.channel == 0 ? 1 : -1) : 0);
                    file.u16(!channel.stereo() ? 1 : (channel.channel == 0 ? 4 : 2));
                }
                file.fixedName("EOS");
                for (int field = 0; field < 26; ++field)
                    file.u8(0);
            });
        });
    });
    file.complete();
    return complete;
}
}

// SFZ text that maps the exported WAV files (in the WAV folder beside it).
bool writeSfz(const juce::File& destination, const juce::String& title, const Session& session,
              const juce::StringArray& waveFiles)
{
    juce::String text;
    text << "// " << title << " - Bronze Sampler Converter\n\n"
         << "<control>\ndefault_path=WAV/\n\n<global>\n\n";
    for (size_t i = 0; i < session.samples.size(); ++i)
    {
        const auto& sample = session.samples[i];
        const bool looped = sample.loop && sample.validLoop(*sample.loop);
        const int releaseFrames = sample.frames() - (looped ? sample.loop->end : sample.sustain);
        const auto release = std::max(0.025, static_cast<double>(releaseFrames) / session.rate);
        text << "<region>\n"
             << "lokey=" << sample.keyLow << " hikey=" << sample.keyHigh
             << " pitch_keycenter=" << sample.note << "\n"
             << "lovel=" << sample.velocityLow << " hivel=" << sample.velocityHigh << "\n"
             << "ampeg_release=" << juce::String(release, 3) << "\n";
        if (looped)
            // SFZ loop_end is the last frame played, inclusive.
            text << "loop_mode=loop_continuous loop_start=" << sample.loop->start
                 << " loop_end=" << (sample.loop->end - 1) << "\n";
        else
            text << "loop_mode=no_loop\n";
        // Alone on its line: the file name may contain spaces.
        text << "sample=" << waveFiles[static_cast<int>(i)] << "\n\n";
    }
    return destination.replaceWithText(text, false, false, "\n");
}

// Kontakt instrument in the Kontakt 1 format, which every later Kontakt opens:
// a 36-byte header, then the instrument as zlib-compressed XML. The zones point
// at the WAV files in the sample folder beside it. Samples that share a release time
// share a group, since the amplitude envelope belongs to the group.
bool writeNki(const juce::File& destination, const juce::String& title, const Session& session,
              const juce::StringArray& waveFiles, const juce::String& sampleFolder, int bits)
{
    const auto number = [](double value) { return juce::String(value, 6); };
    const auto attribute = [](const juce::String& text)
    {
        return text.replace("&", "&amp;").replace("\"", "&quot;").replace("<", "&lt;").replace(">", "&gt;");
    };
    const auto value = [](const juce::String& indent, const char* name, const juce::String& content)
    {
        return indent + "<V name=\"" + name + "\" value=\"" + content + "\"/>\n";
    };
    const auto releaseOf = [&](const Sample& sample)
    {
        const bool looped = sample.loop && sample.validLoop(*sample.loop);
        const int releaseFrames = sample.frames() - (looped ? sample.loop->end : sample.sustain);
        // Milliseconds, rounded to 10 ms so similar samples share a group.
        return juce::roundToInt(std::max(0.025, static_cast<double>(releaseFrames) / session.rate) * 100.0) * 10;
    };
    std::vector<int> releases;
    for (const auto& sample : session.samples)
        if (std::find(releases.begin(), releases.end(), releaseOf(sample)) == releases.end())
            releases.push_back(releaseOf(sample));

    juce::String xml;
    xml << "<?xml version=\"1.0\"?>\n"
        << "<NiSS_Program index=\"0\" name=\"" << attribute(title) << "\" version=\"0.50\">\n  <Parameters>\n";
    const juce::String p = "    ";
    xml << value(p, "midiChannel", "0") << value(p, "output", "0") << value(p, "transpose", "0")
        << value(p, "masterVolume", number(1.0)) << value(p, "masterPan", number(0.5)) << value(p, "masterTune", number(1.0))
        << value(p, "lowVelocity", "1") << value(p, "highVelocity", "127") << value(p, "lowKey", "0") << value(p, "highKey", "127")
        << value(p, "fingerPrint", "256") << value(p, "activeGroupIdx", "0") << value(p, "inputQuantizeMode", "off")
        << value(p, "inputQuantizeNoteValue", "1") << value(p, "muteMode", "none") << value(p, "songTempo", "0")
        << "  </Parameters>\n  <Polyphony>\n    <VoiceGroup index=\"0\" version=\"0.60\">\n";
    const juce::String v = "      ";
    xml << value(v, "name", "&lt;instrument>") << value(v, "mode", "kill_oldest") << value(v, "preferReleased", "yes")
        << value(v, "maxNumVoices", "64") << value(v, "msFadeTime", "10") << value(v, "exclusionGroup", "-1")
        << "    </VoiceGroup>\n  </Polyphony>\n";
    for (const auto* effect : { "FXDelay version=\"0.50\"", "FXChorus version=\"0.50\"", "FXFlanger version=\"0.50\"",
                                "FXPhaser version=\"0.50\"", "FXReverb version=\"0.50\"", "FXCompressor version=\"0.60\"",
                                "FXInverter version=\"0.60\"", "FXLoFi version=\"0.60\"", "FXShaper version=\"0.60\"",
                                "FXStereo version=\"0.70\"", "FXFilter version=\"0.60\"", "FXDistortion version=\"0.60\"" })
        xml << "  <" << effect << "/>\n";

    xml << "  <Groups>\n";
    const juce::String g = "        ";
    for (size_t index = 0; index < releases.size(); ++index)
    {
        xml << "    <NiSS_Group index=\"" << static_cast<int>(index) << "\" name=\"Release " << releases[index]
            << " ms\" version=\"0.60\">\n      <Parameters>\n";
        xml << value(g, "volume", "1.0") << value(g, "pan", "0.5") << value(g, "tune", "1.0") << value(g, "keyTracking", "yes")
            << value(g, "reverse", "no") << value(g, "releaseTrigger", "no") << value(g, "releaseTriggerNoteMonophonic", "no")
            << value(g, "m_bMuted", "no") << value(g, "m_bSolo", "no") << value(g, "m_iRow", "-1") << value(g, "m_iCol", "-1")
            << value(g, "rlsTrigCounter", "0") << value(g, "output", "0") << value(g, "midiChannel", "0")
            << value(g, "voiceGroup", "-1") << value(g, "selectedForEdit", index == 0 ? "yes" : "no")
            << "      </Parameters>\n      <PlayPosOffset version=\"0.50\"/>\n      <LoopOffset version=\"0.50\"/>\n"
            << "      <SendLevels version=\"0.50\"/>\n      <GroupStart>\n"
            << "        <StartCriteria index=\"0\" version=\"0.70\">\n" << value("          ", "mode", "always")
            << value("          ", "cycleClass", "0") << value("          ", "nextCriteria", "and") << "        </StartCriteria>\n";
        for (int criteria = 1; criteria <= 3; ++criteria)
            xml << "        <StartCriteria index=\"" << criteria << "\" version=\"0.70\"/>\n";
        xml << "      </GroupStart>\n      <Grain version=\"0.70\"/>\n      <Filter version=\"0.70\">\n"
            << value(g, "type", "lp2pole") << value(g, "executionOrder", "1") << value(g, "bypass", "yes")
            << value(g, "cutoff", number(1.0)) << value(g, "resonance", number(0.0)) << "      </Filter>\n";
        for (const auto* effect : { "FXCompressor version=\"0.60\"", "FXInverter version=\"0.60\"", "FXLoFi version=\"0.60\"",
                                    "FXShaper version=\"0.60\"", "FXStereo version=\"0.70\"", "FXDistortion version=\"0.60\"" })
            xml << "      <" << effect << "/>\n";
        xml << "      <IntModulators>\n";
        const char* targets[] = { "volume", "filterCutoff", "pitch" };
        for (int modulator = 0; modulator < 3; ++modulator)
        {
            const bool amplitude = modulator == 0;
            const juce::String e = "            ";
            xml << "        <NiSS_IntMod index=\"" << modulator << "\" version=\"0.50\">\n"
                << value("          ", "target", targets[modulator]) << value("          ", "intensity", number(amplitude ? 1.0 : 0.0))
                << value("          ", "bypass", "no") << value("          ", "retrigger", "yes")
                << "          <Envelope type=\"ahdsr\" version=\"0.60\">\n"
                << value(e, "atkCurving", number(0.0)) << value(e, "attack", number(0.0)) << value(e, "decay", number(0.0))
                << value(e, "hold", number(0.0)) << value(e, "release", number(amplitude ? releases[index] : 0.0))
                << value(e, "sustain", number(amplitude ? 1.0 : 0.0)) << "          </Envelope>\n        </NiSS_IntMod>\n";
        }
        xml << "      </IntModulators>\n      <ExtModulators>\n";
        const struct { const char* target; double intensity; const char* source; } external[] = {
            { "volume", 1.0, "velocity" }, { "pitch", 2.0 / 12.0, "pitchBend" }, { "filterCutoff", 0.0, "velocity" } };
        for (int modulator = 0; modulator < 3; ++modulator)
            xml << "        <NiSS_ExtMod index=\"" << modulator << "\" version=\"0.80\">\n"
                << value("          ", "target", external[modulator].target)
                << value("          ", "intensity", number(external[modulator].intensity))
                << value("          ", "bypass", "no") << value("          ", "delay", "0")
                << value("          ", "source", external[modulator].source) << "        </NiSS_ExtMod>\n";
        xml << "      </ExtModulators>\n    </NiSS_Group>\n";
    }
    xml << "  </Groups>\n  <Zones>\n";

    std::uint64_t sampleBytes = 0;
    const juce::String z = "        ";
    for (size_t i = 0; i < session.samples.size(); ++i)
    {
        const auto& sample = session.samples[i];
        sampleBytes += static_cast<std::uint64_t>(sample.frames()) * sample.channels.size() * static_cast<unsigned>(bits / 8);
        const auto group = std::find(releases.begin(), releases.end(), releaseOf(sample)) - releases.begin();
        xml << "    <NiSS_Zone index=\"" << static_cast<int>(i) << "\" groupIdx=\"" << static_cast<int>(group)
            << "\" version=\"0.60\">\n      <Parameters>\n"
            << value(z, "sampleStart", "0") << value(z, "sampleEnd", juce::String(sample.frames()))
            << value(z, "lowVelocity", juce::String(sample.velocityLow)) << value(z, "highVelocity", juce::String(sample.velocityHigh))
            << value(z, "lowKey", juce::String(sample.keyLow)) << value(z, "highKey", juce::String(sample.keyHigh))
            << value(z, "fadeLowVelo", "0") << value(z, "fadeHighVelo", "0") << value(z, "fadeLowKey", "0") << value(z, "fadeHighKey", "0")
            << value(z, "rootKey", juce::String(sample.note)) << value(z, "zoneVolume", number(1.0))
            << value(z, "zonePan", number(0.5)) << value(z, "zoneTune", number(1.0))
            << value(z, "slicerSens", "0") << value(z, "sourceZoneIdx", "-1") << value(z, "sourceZoneSliceIdx", "-1")
            << value(z, "expandedSliceKey", "-1") << value(z, "origTempo", "-1")
            << value(z, "mRetriggerInfo.active", "no") << value(z, "mRetriggerInfo.clockCount", "0")
            << value(z, "mRetriggerInfo.lengthMode", "-1") << value(z, "mRetriggerInfo.bars", "-1")
            << value(z, "mRetriggerInfo.beats", "-1") << value(z, "mRetriggerInfo.signNominator", "-1")
            << value(z, "mRetriggerInfo.signDenominator", "-1") << "      </Parameters>\n      <Loops>\n";
        if (sample.loop && sample.validLoop(*sample.loop))
        {
            // Loops while the key is held, then plays on into the release, like the SF2.
            // The crossfade is already in the WAV data.
            const juce::String l = "          ";
            xml << "        <Loop index=\"0\" version=\"0.60\">\n"
                << value(l, "loopStart", juce::String(sample.loop->start))
                << value(l, "loopLength", juce::String(sample.loop->end - sample.loop->start))
                << value(l, "loopCount", "0") << value(l, "mode", "until_release") << value(l, "alternatingLoop", "no")
                << value(l, "loopTuning", "1.0") << value(l, "xfadeLength", "0") << "        </Loop>\n";
        }
        // Relative path with backslashes, as Kontakt itself writes it.
        xml << "      </Loops>\n      <Sample>\n"
            << value(z, "file", attribute(sampleFolder + "\\" + waveFiles[static_cast<int>(i)]))
            << "      </Sample>\n    </NiSS_Zone>\n";
    }
    xml << "  </Zones>\n</NiSS_Program>\n";

    juce::FileOutputStream stream(destination);
    if (!stream.openedOk())
        return false;
    stream.setPosition(0);
    stream.truncate();
    const auto u32 = [&](std::uint32_t word) { stream.writeInt(static_cast<int>(word)); }; // little-endian
    u32(0xB36EE55E);           // Kontakt 1 instrument
    u32(0x24);                 // where the zlib data starts
    stream.writeShort(0x50);   // header version
    stream.writeShort(0x02);   // written on Windows: the sample paths use backslashes
    u32(0); u32(0);
    u32(1);
    u32(static_cast<std::uint32_t>(juce::Time::currentTimeMillis() / 1000));
    u32(static_cast<std::uint32_t>(std::min<std::uint64_t>(sampleBytes, 0xFFFFFFFFu)));
    u32(0);
    {
        juce::GZIPCompressorOutputStream zlib(stream, 6); // windowBits 0: zlib wrapper
        const auto utf8 = xml.toRawUTF8();
        if (!zlib.write(utf8, std::strlen(utf8)))
            return false;
        zlib.flush();
    }
    stream.flush();
    return stream.getStatus().wasOk();
}

juce::File exportSession(const Session& captured, const juce::File& folder, const juce::String& name,
                         Output type, int bits, const Progress& progress, const Cancel& cancelled, bool normalize)
{
    if (captured.samples.empty())
        throw std::runtime_error("Capture pelo menos uma amostra para exportar.");
    // Normalized export: a copy of the samples (same audio) with one gain applied on read.
    Session normalized;
    if (normalize)
    {
        int peak = 0;
        for (const auto& sample : captured.samples)
            for (size_t c = 0; c < sample.channels.size(); ++c)
                for (int frame = 0; frame < sample.frames(); ++frame)
                    peak = std::max(peak, std::abs(sample.at(c, frame)));
        if (peak > 0)
        {
            const auto target = juce::Decibels::decibelsToGain(-1.0f) * static_cast<float>(pcmScale);
            normalized.rate = captured.rate;
            normalized.bankName = captured.bankName;
            normalized.samplePrefix = captured.samplePrefix;
            normalized.samples = captured.samples;
            for (auto& sample : normalized.samples)
                sample.gain = target / static_cast<float>(peak);
        }
    }
    const Session& session = normalized.samples.empty() ? captured : normalized;
    if (!folder.isDirectory())
        throw std::runtime_error("Selecione uma pasta de destino válida.");

    auto title = juce::File::createLegalFileName(name.trim()).substring(0, 75).trimCharactersAtEnd(" .");
    const auto stem = title.upToFirstOccurrenceOf(".", false, false).toUpperCase();
    const bool reserved = stem == "CON" || stem == "PRN" || stem == "AUX" || stem == "NUL"
        || (stem.length() == 4 && (stem.startsWith("COM") || stem.startsWith("LPT"))
            && stem.getLastCharacter() >= '1' && stem.getLastCharacter() <= '9');
    if (title.isEmpty() || title.startsWithChar('.') || reserved)
        title = "Instrumento";

    if (!type.wav && !type.sf2)
        throw std::runtime_error("Escolha um formato de exportação.");
    type.wav = type.wav || type.sfz || type.nki; // the SFZ and the NKI map the WAV files
    const bool single = type.sf2 && !type.wav;
    const float wavShare = type.sf2 && type.wav ? 0.5f : 1.0f;
    if (type.sf2)
    {
        size_t generators = 0;
        std::uint64_t samplePoints = 0;
        for (const auto& sample : session.samples)
        {
            generators += sample.channels.size() == 2 ? 12 : 5;
            samplePoints += (static_cast<std::uint64_t>(sample.frames()) + guardSamples) * sample.channels.size();
        }
        if (generators > 65535)
            throw std::runtime_error("O banco excede o limite de zonas do SF2. Reduza a captura ou exporte em WAV.");
        if (samplePoints * static_cast<unsigned>(bits / 8) > std::numeric_limits<std::uint32_t>::max())
            throw std::runtime_error("O áudio ultrapassa o tamanho aceito pelo SF2. Exporte em WAV.");
    }

    const auto prefix = juce::File::createLegalFileName(session.samplePrefix.trim()).substring(0, 55).trimCharactersAtEnd(" .");
    const auto target = folder.getNonexistentChildFile(title, single ? ".sf2" : "", false);
    const auto temporary = folder.getChildFile(".bronze-" + juce::Uuid().toString());
    if (temporary.createDirectory().failed())
        throw std::runtime_error("Não foi possível criar a pasta de exportação.");

    struct Cleanup
    {
        juce::File folder;
        ~Cleanup() { if (folder.isDirectory()) folder.deleteRecursively(); }
    } cleanup { temporary };

    // An NKI on its own keeps its samples in "Samples"; beside an SF2 or SFZ they stay in "WAV".
    const juce::String sampleFolder = type.nki && !type.sf2 && !type.sfz ? "Samples" : "WAV";
    juce::StringArray waveFiles;
    if (type.wav)
    {
        // Only WAV: the files go straight into the export folder.
        const auto wav = !type.sf2 && !type.sfz && !type.nki ? temporary : temporary.getChildFile(sampleFolder);
        if (wav != temporary && wav.createDirectory().failed())
            throw std::runtime_error("Não foi possível criar a pasta das amostras.");
        // "<nome da amostra> - <nota>.wav" (A-1, C0, C#0...). Com mais de uma
        // velocity na mesma nota, a velocity entra no nome para não sobrescrever.
        std::map<int, int> perNote;
        for (const auto& sample : session.samples)
            ++perNote[sample.note];
        const auto base = prefix.isNotEmpty() ? prefix : title;
        juce::StringArray used;
        for (size_t i = 0; i < session.samples.size(); ++i)
        {
            const auto& sample = session.samples[i];
            auto name = base + " - " + noteName(sample.note);
            if (perNote[sample.note] > 1)
                name << " V" << sample.velocity;
            auto stem = name;
            for (int copy = 2; used.contains(stem, true); ++copy)
                stem = name + " (" + juce::String(copy) + ")";
            used.add(stem);
            const auto file = wav.getChildFile(stem + ".wav");
            waveFiles.add(file.getFileName());
            if (cancelled() || !writeWave(file, sample, session.rate, bits, cancelled))
                return {};
            progress(wavShare * static_cast<float>(i + 1) / static_cast<float>(session.samples.size()));
        }
    }
    if (type.sfz && !writeSfz(temporary.getChildFile(title + ".sfz"), title, session, waveFiles))
        throw std::runtime_error("Não foi possível gravar o arquivo SFZ.");
    if (type.nki && !writeNki(temporary.getChildFile(title + ".nki"), title, session, waveFiles, sampleFolder, bits))
        throw std::runtime_error("Não foi possível gravar o arquivo NKI.");
    const auto sf2 = temporary.getChildFile(title + ".sf2");
    if (type.sf2)
    {
        if (!writeSoundFont(sf2, title, prefix, session, bits, [&](float value)
        {
            progress(type.wav ? 0.5f + value * 0.5f : value);
        }, cancelled))
            return {};
    }
    if (cancelled())
        return {};
    // Publish a completed export with a same-directory rename.
    const auto source = single ? sf2 : temporary;
    if (target.exists() || !source.moveFileTo(target))
        throw std::runtime_error("Não foi possível mover a exportação para o destino.");
    return target;
}
}
