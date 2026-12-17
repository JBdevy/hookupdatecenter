#include "NkiMap.h"
#include <fastlz.h>
#include <stdexcept>

namespace bronze
{
namespace
{
using Bytes = std::span<const std::uint8_t>;
constexpr size_t maxMetadata = 16 * 1024 * 1024;

[[noreturn]] void invalidNki()
{
    throw std::runtime_error("O arquivo .nki está incompleto ou contém um mapa inválido.");
}

[[noreturn]] void unsupportedNki()
{
    throw std::runtime_error("Este formato de .nki não é compatível com Map NKI. Selecione um instrumento Kontakt sem proteção.");
}

void requireOneGroup(size_t count)
{
    if (count != 1)
        throw std::runtime_error("Map NKI aceita instrumentos com exatamente 1 grupo. Grupos encontrados: " + std::to_string(count) + ".");
}

class Reader
{
public:
    explicit Reader(Bytes data) : remaining(data) {}

    Bytes take(size_t size)
    {
        if (size > remaining.size())
            invalidNki();
        const auto bytes = remaining.first(size);
        remaining = remaining.subspan(size);
        return bytes;
    }

    unsigned u8() { return take(1)[0]; }
    unsigned u16() { return juce::ByteOrder::littleEndianShort(take(2).data()); }
    unsigned u32() { return juce::ByteOrder::littleEndianInt(take(4).data()); }

    Bytes sized32()
    {
        return take(u32());
    }

    Bytes sized64()
    {
        const auto size = u32();
        const auto upper = u32();
        if (upper != 0 || size < 8)
            invalidNki();
        return take(size - 8);
    }

    bool empty() const { return remaining.empty(); }

private:
    Bytes remaining;
};

struct KontaktObject
{
    unsigned version;
    Bytes parameters;
    Bytes children;
};

KontaktObject readObject(Reader& object)
{
    if (object.u8() != 1)
        unsupportedNki();
    const auto version = object.u16();
    (void) object.sized32(); // Private data.
    return { version, object.sized32(), object.sized32() };
}

void appendZone(std::vector<KeyZone>& zones, int root, int low, int high, int velocityLow, int velocityHigh)
{
    // Kontakt can include velocity 0 in a range. A MIDI note-on with velocity 0 means note-off.
    velocityLow = std::max(1, velocityLow);
    if (root < 0 || root > 127 || low < 0 || high > 127 || low > high
        || velocityLow > velocityHigh || velocityHigh > 127 || zones.size() >= maxExplicitZones)
        invalidNki();
    zones.push_back({ root, low, high, { { velocityHigh, velocityLow, velocityHigh } } });
}

std::vector<KeyZone> readProgram(Bytes program)
{
    Reader object(program);
    Reader chunks(readObject(object).children);
    std::vector<KeyZone> zones;
    bool foundGroups = false, foundZones = false;
    while (!chunks.empty())
    {
        const auto id = chunks.u16();
        Reader data(chunks.sized32());
        if (id == 0x33) // Group list.
        {
            if (foundGroups)
                invalidNki();
            requireOneGroup(data.u32());
            (void) readObject(data);
            if (!data.empty())
                invalidNki();
            foundGroups = true;
        }
        else if (id == 0x34) // Zone list.
        {
            if (foundZones)
                invalidNki();
            const auto count = data.u32();
            if (count > maxExplicitZones)
                invalidNki();
            zones.reserve(count);
            for (unsigned i = 0; i < count; ++i)
            {
                if (data.u32() != 0) // Index of the zone's group.
                    invalidNki();
                const auto zone = readObject(data);
                if (zone.version < 0x95 || zone.version > 0x9c)
                    unsupportedNki();
                Reader values(zone.parameters);
                (void) values.take(12); // Sample start, end and start modulation.
                const int velocityLow = static_cast<int>(values.u16());
                const int velocityHigh = static_cast<int>(values.u16());
                const int low = static_cast<int>(values.u16());
                const int high = static_cast<int>(values.u16());
                (void) values.take(8); // Key and velocity fades.
                const int root = static_cast<int>(values.u16());
                appendZone(zones, root, low, high, velocityLow, velocityHigh);
            }
            if (!data.empty())
                invalidNki();
            foundZones = true;
        }
    }
    if (!foundGroups || !foundZones || !object.empty())
        invalidNki();
    return zones;
}

void readPreset(Bytes preset, std::optional<std::vector<KeyZone>>& result)
{
    Reader chunks(preset);
    while (!chunks.empty())
    {
        const auto id = chunks.u16();
        const auto body = chunks.sized32();
        if (id == 0x28) // Instrument program.
        {
            if (result)
                throw std::runtime_error("Selecione um .nki com apenas um instrumento.");
            result = readProgram(body);
        }
    }
}

struct PresetSearch
{
    std::optional<std::vector<KeyZone>> zones;
    size_t remainingExpansion = maxMetadata;
};

void visitContainer(Reader& source, PresetSearch& search, unsigned depth);

void visitProperties(Bytes block, PresetSearch& search, unsigned depth)
{
    if (depth > 64)
        invalidNki();
    Reader property(block);
    (void) property.take(4); // Domain.
    const auto type = property.u32();
    if (property.u32() != 1)
        unsupportedNki();
    if (type == 1)
        return; // Terminator.
    visitProperties(property.sized64(), search, depth + 1);
    if (type == 109) // Preset data.
    {
        if (property.u32() != 1)
            unsupportedNki();
        (void) property.u32(); // Dictionary type.
        if (property.u32() != 1)
            unsupportedNki();
        const auto length = property.u32();
        (void) property.u32(); // Dictionary reference.
        readPreset(property.take(length), search.zones);
    }
    else if (type == 115) // Nested sound container, optionally compressed with FastLZ.
    {
        if (property.u32() != 1)
            unsupportedNki();
        if (property.u8() == 0)
            visitContainer(property, search, depth + 1);
        else
        {
            const auto length = property.u32();
            const auto compressed = property.sized32();
            if (length < 48 || length > search.remainingExpansion || compressed.size() < 4 || compressed.size() > maxMetadata)
                invalidNki();
            search.remainingExpansion -= length;
            std::vector<std::uint8_t> unpacked(length);
            if (fastlz_decompress(compressed.data(), static_cast<int>(compressed.size()),
                                  unpacked.data(), static_cast<int>(length)) != static_cast<int>(length))
                unsupportedNki();
            Reader subtree(unpacked);
            visitContainer(subtree, search, depth + 1);
            if (!subtree.empty())
                invalidNki();
        }
    }
}

void visitContainer(Reader& source, PresetSearch& search, unsigned depth)
{
    if (depth > 64)
        invalidNki();
    Reader item(source.sized64());
    if (item.u32() != 1 || item.u32() != 0x6e697368) // "hsin"
        unsupportedNki();
    (void) item.take(24); // Flags and UUID.
    visitProperties(item.sized64(), search, depth);
    (void) item.u32(); // Child list version.
    const auto count = item.u32();
    for (unsigned i = 0; i < count; ++i)
    {
        (void) item.take(12); // Child index, domain and type.
        visitContainer(item, search, depth + 1);
    }
    if (!item.empty())
        invalidNki();
}

int xmlNumber(const juce::XmlElement& parameters, const char* name)
{
    for (const auto* entry : parameters.getChildWithTagNameIterator("V"))
    {
        if (entry->getStringAttribute("name") != name)
            continue;
        const auto value = entry->getStringAttribute("value");
        if (value.isEmpty() || value.length() > 3 || !value.containsOnly("0123456789"))
            invalidNki();
        return value.getIntValue();
    }
    invalidNki();
}

std::vector<KeyZone> readLegacy(juce::FileInputStream& stream, int offset)
{
    if (offset < 36 || !stream.setPosition(offset))
        invalidNki();
    juce::GZIPDecompressorInputStream decompressed(&stream, false, juce::GZIPDecompressorInputStream::zlibFormat);
    juce::MemoryBlock bytes;
    decompressed.readIntoMemoryBlock(bytes, maxMetadata + 1);
    if (bytes.getSize() > maxMetadata)
        invalidNki();
    const auto text = juce::String::createStringFromData(bytes.getData(), static_cast<int>(bytes.getSize()));
    if (text.containsIgnoreCase("<!DOCTYPE") || text.containsIgnoreCase("<!ENTITY"))
        invalidNki();
    const auto xml = juce::XmlDocument::parse(text);
    if (!xml || !xml->hasTagName("NiSS_Program"))
        invalidNki();
    const auto* groups = xml->getChildByName("Groups");
    const auto* source = xml->getChildByName("Zones");
    if (!groups || !source)
        invalidNki();
    requireOneGroup(static_cast<size_t>(groups->getNumChildElements()));
    if (!groups->getChildByName("NiSS_Group"))
        invalidNki();
    std::vector<KeyZone> zones;
    for (const auto* zone : source->getChildWithTagNameIterator("NiSS_Zone"))
    {
        if (zone->getStringAttribute("groupIdx") != "0")
            invalidNki();
        const auto* parameters = zone->getChildByName("Parameters");
        if (!parameters)
            invalidNki();
        appendZone(zones, xmlNumber(*parameters, "rootKey"), xmlNumber(*parameters, "lowKey"),
                   xmlNumber(*parameters, "highKey"), xmlNumber(*parameters, "lowVelocity"),
                   xmlNumber(*parameters, "highVelocity"));
    }
    return zones;
}
}

std::vector<KeyZone> readNkiMap(const juce::File& file)
{
    juce::FileInputStream stream(file);
    if (!stream.openedOk())
        throw std::runtime_error("Não foi possível abrir o arquivo .nki.");
    std::array<std::uint8_t, 16> header {};
    if (stream.read(header.data(), static_cast<int>(header.size())) != static_cast<int>(header.size()))
        invalidNki();

    std::vector<KeyZone> zones;
    const auto magic = juce::ByteOrder::littleEndianInt(header.data());
    if (magic == 0xb36ee55e || magic == 0x5ee56eb3) // Kontakt 1, including the Bronze export.
    {
        const auto offset = magic == 0xb36ee55e ? juce::ByteOrder::littleEndianInt(header.data() + 4)
                                                : juce::ByteOrder::bigEndianInt(header.data() + 4);
        if (offset > maxMetadata)
            invalidNki();
        zones = readLegacy(stream, static_cast<int>(offset));
    }
    else if (juce::ByteOrder::littleEndianInt(header.data() + 12) == 0x6e697368)
    {
        const auto size = juce::ByteOrder::littleEndianInt(header.data());
        if (size < header.size() || size > maxMetadata || size > stream.getTotalLength()
            || juce::ByteOrder::littleEndianInt(header.data() + 4) != 0 || !stream.setPosition(0))
            invalidNki();
        std::vector<std::uint8_t> metadata(size);
        if (stream.read(metadata.data(), static_cast<int>(size)) != static_cast<int>(size))
            invalidNki();
        Reader sound(metadata);
        PresetSearch search;
        visitContainer(sound, search, 0);
        if (!search.zones)
            unsupportedNki();
        zones = std::move(*search.zones);
    }
    else
        unsupportedNki();

    if (zones.empty())
        throw std::runtime_error("O grupo deste .nki não contém zonas.");
    return zones;
}
}
