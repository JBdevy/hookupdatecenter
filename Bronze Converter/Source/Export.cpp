#include "Export.h"
#include <array>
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
                    for (const auto& channel : sample.channels)
                    {
                        const int value = channel[static_cast<size_t>(cursor + i)];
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
    const auto writeChannel = [&](std::span<const std::int32_t> samples, bool leastSignificant)
    {
        const int byteCount = leastSignificant ? 1 : 2;
        std::array<std::uint8_t, 16384> buffer;
        const size_t capacity = buffer.size() / static_cast<size_t>(byteCount);
        for (size_t start = 0; start < samples.size(); start += capacity)
        {
            const auto length = std::min(capacity, samples.size() - start);
            auto* output = buffer.data();
            for (size_t i = start; i < start + length; ++i)
            {
                const int value = samples[i];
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
                        writeChannel(channel, false);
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
                        writeChannel(channel.sample.channels[static_cast<size_t>(channel.channel)], true);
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

juce::File exportSession(const Session& session, const juce::File& folder, const juce::String& name,
                         Output type, int bits, const Progress& progress, const Cancel& cancelled)
{
    if (session.samples.empty())
        throw std::runtime_error("Capture pelo menos uma amostra para exportar.");
    if (!folder.isDirectory())
        throw std::runtime_error("Selecione uma pasta de destino válida.");

    auto title = juce::File::createLegalFileName(name.trim()).substring(0, 75).trimCharactersAtEnd(" .");
    const auto stem = title.upToFirstOccurrenceOf(".", false, false).toUpperCase();
    const bool reserved = stem == "CON" || stem == "PRN" || stem == "AUX" || stem == "NUL"
        || (stem.length() == 4 && (stem.startsWith("COM") || stem.startsWith("LPT"))
            && stem.getLastCharacter() >= '1' && stem.getLastCharacter() <= '9');
    if (title.isEmpty() || title.startsWithChar('.') || reserved)
        title = "Instrumento";

    if (type != Output::wav)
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
    const auto target = folder.getNonexistentChildFile(title, type == Output::sf2 ? ".sf2" : "", false);
    const auto temporary = folder.getChildFile(".bronze-" + juce::Uuid().toString());
    if (temporary.createDirectory().failed())
        throw std::runtime_error("Não foi possível criar a pasta de exportação.");

    struct Cleanup
    {
        juce::File folder;
        ~Cleanup() { if (folder.isDirectory()) folder.deleteRecursively(); }
    } cleanup { temporary };

    if (type != Output::sf2)
    {
        const auto wav = type == Output::wav ? temporary : temporary.getChildFile("WAV");
        if (wav != temporary && wav.createDirectory().failed())
            throw std::runtime_error("Não foi possível criar a pasta WAV.");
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
            if (cancelled() || !writeWave(file, sample, session.rate, bits, cancelled))
                return {};
            const float share = type == Output::both ? 0.5f : 1.0f;
            progress(share * static_cast<float>(i + 1) / static_cast<float>(session.samples.size()));
        }
    }
    const auto sf2 = temporary.getChildFile(title + ".sf2");
    if (type != Output::wav)
    {
        if (!writeSoundFont(sf2, title, prefix, session, bits, [&](float value)
        {
            progress(type == Output::both ? 0.5f + value * 0.5f : value);
        }, cancelled))
            return {};
    }
    if (cancelled())
        return {};
    // Publish a completed export with a same-directory rename.
    const auto source = type == Output::sf2 ? sf2 : temporary;
    if (target.exists() || !source.moveFileTo(target))
        throw std::runtime_error("Não foi possível mover a exportação para o destino.");
    return target;
}
}
