#pragma once
#include "Common.h"
#include <array>

namespace catlive {
// A granule counts decoded samples at the END of an Ogg page. A complete
// packet on the next page starts at that granule minus Opus pre-skip.
struct OggOpusSeekIndex {
    struct Entry { int64 sample, offset; };
    std::vector<Entry> pages;

    static std::shared_ptr<const OggOpusSeekIndex> inspect(const File& file, const std::function<void()>& checkpoint) {
        FileInputStream source(file);
        if (!source.openedOk()) return {};
        const auto size = source.getTotalLength();
        std::array<uint8, 282> header{}; // fixed header plus at most 255 lacing values
        uint32 serial = 0;
        int preSkip = 0;
        int64 previousGranule = -1;
        bool endSeen = false;
        auto index = std::make_shared<OggOpusSeekIndex>();
        for (int64 offset = 0, page = 0; offset < size; ++page) {
            if (page % 64 == 0 && checkpoint) checkpoint();
            if (endSeen || !source.setPosition(offset)) return {}; // chained Ogg uses its own timeline
            const auto read = source.read(header.data(), int(header.size()));
            if (read < 27 || std::memcmp(header.data(), "OggS", 4) || header[4] != 0) return {};
            const auto count = header[26];
            const int body = 27 + count;
            if (read < body) return {};
            int pageBytes = body;
            for (int i = 0; i < count; ++i) pageBytes += header[27 + i];
            if (pageBytes > size - offset) return {};
            const auto flags = header[5];
            const auto stream = ByteOrder::littleEndianInt(header.data() + 14);
            const auto granule = int64(ByteOrder::littleEndianInt64(header.data() + 6));
            if (page == 0) {
                if (flags != 2 || offset != 0 || read < body + 19 || count == 0 || header[27] < 19 ||
                    std::memcmp(header.data() + body, "OpusHead", 8)) return {};
                serial = stream;
                preSkip = ByteOrder::littleEndianShort(header.data() + body + 10);
            } else if (stream != serial || (flags & 2)) return {};
            if (page >= 3 && !(flags & 1) && previousGranule > preSkip && granule > previousGranule) {
                const auto sample = previousGranule - preSkip;
                // Bound the map for long recordings and for encoders with tiny pages.
                if (index->pages.empty() || sample - index->pages.back().sample >= 24000)
                    index->pages.push_back({sample, offset});
            }
            if (granule >= 0 && previousGranule > granule) return {};
            previousGranule = granule;
            endSeen = (flags & 4) != 0;
            offset += pageBytes;
        }
        if (!endSeen || index->pages.empty()) return {};
        return index;
    }
};

struct PreparedContainerInfo {
    double rate;
    int64 frames;
    unsigned channels;
};
std::unique_ptr<AudioFormatReader> openFFmpegAudio(const File&, std::shared_ptr<const OggOpusSeekIndex>);
std::optional<PreparedContainerInfo> prepareContainerAudio(AudioFormatManager&, const File&, bool reserveAtCursor,
                                                          const std::function<void()>& checkpoint);
}
