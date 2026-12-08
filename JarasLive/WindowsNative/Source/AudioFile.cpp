#include "AudioFile.h"
#include "../../Core/Audio/DiskIOActivity.hpp"
#include <cstdio>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <cstdlib>
#include <cwchar>
#include <functional>
#include <fstream>
#include <limits>
#include <map>
#include <mutex>
#include <tuple>
#include <stdexcept>
#include <string>
#include <vector>

#define DR_WAV_IMPLEMENTATION
#include "../ThirdParty/dr_libs/dr_wav.h"
#define DR_MP3_FLOAT_OUTPUT
#define DR_MP3_IMPLEMENTATION
#include "../ThirdParty/dr_libs/dr_mp3.h"
#define DR_FLAC_IMPLEMENTATION
#include "../ThirdParty/dr_libs/dr_flac.h"

namespace catlive::native {
namespace {
constexpr std::size_t decodeBlock = 4096;
constexpr std::uint32_t maximumChannels = 128;
constexpr std::uint64_t unknownPosition = std::numeric_limits<std::uint64_t>::max();

bool starts(const std::array<char, 16>& header, const char* value, std::size_t size) {
    return std::memcmp(header.data(), value, size) == 0;
}
void validInfo(const AudioFileInfo& info) {
    if (info.channels == 0 || info.channels > maximumChannels ||
        info.sampleRate == 0 || info.sampleRate > 768000 ||
        info.frameCount > static_cast<std::uint64_t>(std::numeric_limits<std::int64_t>::max()))
        throw std::runtime_error("Unsupported audio channel count, rate or length.");
}
void validBuffer(const void* destination, std::size_t channels, std::size_t frames) {
    if (channels == 0 || channels > maximumChannels || (frames != 0 && !destination) ||
        frames > std::numeric_limits<std::size_t>::max() / channels / sizeof(float))
        throw std::invalid_argument("Invalid audio destination buffer.");
}

// Some exporters pad a short MP3 with zero bytes up to the other stems' file
// sizes. Expose only its complete MPEG frames to the decoder, as Core Audio
// does. Never rewrite the source or accept a nonzero/truncated trailing frame.
struct PaddedMP3Input {
    std::ifstream stream;
    std::uint64_t length = 0;
    explicit PaddedMP3Input(const std::filesystem::path& path) : stream(path, std::ios::binary) {}
    const std::function<bool()>* const* cancellation = nullptr;
    bool cancelled() const { return cancellation && *cancellation && (**cancellation)(); }
    bool findAudioEnd(std::uint64_t encodedBytes) {
        std::array<drmp3_uint8, 10> header{};
        if (!stream.read(reinterpret_cast<char*>(header.data()), header.size())) return false;
        std::uint64_t cursor = 0;
        if (std::memcmp(header.data(), "ID3", 3) == 0) {
            if (header[3] < 2 || header[3] > 4) return false;
            for (int i = 6; i < 10; ++i) {
                if (header[i] & 0x80) return false;
                cursor = (cursor << 7) | header[i];
            }
            cursor += 10 + ((header[3] == 4 && (header[5] & 0x10)) ? 10 : 0);
        }
        std::array<drmp3_uint8, 4> first{};
        std::size_t frames = 0;
        while (cursor + 4 <= encodedBytes) {
            if (cancelled()) return false;
            stream.seekg(static_cast<std::streamoff>(cursor));
            if (!stream.read(reinterpret_cast<char*>(header.data()), 4)) return false;
            if (!drmp3_hdr_valid(header.data())) break;
            if (frames && !drmp3_hdr_compare(first.data(), header.data())) return false;
            const int bytes = drmp3_hdr_frame_bytes(header.data(), 0) + drmp3_hdr_padding(header.data());
            if (bytes < 4 || static_cast<std::uint64_t>(bytes) > encodedBytes - cursor) return false;
            if (!frames) std::copy_n(header.begin(), 4, first.begin());
            cursor += static_cast<std::uint64_t>(bytes);
            ++frames;
        }
        if (frames < 2 || cursor >= encodedBytes) return false;
        length = cursor;
        stream.clear(); stream.seekg(static_cast<std::streamoff>(cursor));
        std::array<char, 65536> padding{};
        while (cursor < encodedBytes) {
            if (cancelled()) return false;
            const auto count = static_cast<std::streamsize>(std::min<std::uint64_t>(padding.size(), encodedBytes - cursor));
            if (!stream.read(padding.data(), count) ||
                !std::all_of(padding.begin(), padding.begin() + count, [](char value) { return value == 0; })) return false;
            cursor += static_cast<std::uint64_t>(count);
        }
        stream.clear(); stream.seekg(0);
        return true;
    }
    static size_t read(void* context, void* destination, size_t bytes) {
        auto& input = *static_cast<PaddedMP3Input*>(context);
        if (input.cancelled()) return 0;
        const auto position = input.stream.tellg();
        if (position < 0 || static_cast<std::uint64_t>(position) >= input.length) return 0;
        const auto count = static_cast<std::streamsize>(std::min<std::uint64_t>(bytes, input.length - static_cast<std::uint64_t>(position)));
        const audio::DiskIOActivity::Operation io(audio::diskIOActivity);
        input.stream.read(static_cast<char*>(destination), count);
        return static_cast<size_t>(input.stream.gcount());
    }
    static drmp3_bool32 seek(void* context, int offset, drmp3_seek_origin origin) {
        auto& input = *static_cast<PaddedMP3Input*>(context);
        if (input.cancelled()) return DRMP3_FALSE;
        const auto base = origin == DRMP3_SEEK_SET ? std::int64_t(0)
            : origin == DRMP3_SEEK_END ? static_cast<std::int64_t>(input.length)
            : static_cast<std::int64_t>(input.stream.tellg());
        if (base < 0 || offset < -base ||
            (offset > 0 && base > std::numeric_limits<std::int64_t>::max() - offset)) return DRMP3_FALSE;
        const auto target = base + offset;
        if (static_cast<std::uint64_t>(target) > input.length) return DRMP3_FALSE;
        const audio::DiskIOActivity::Operation io(audio::diskIOActivity);
        input.stream.clear(); input.stream.seekg(target);
        return input.stream ? DRMP3_TRUE : DRMP3_FALSE;
    }
    static drmp3_bool32 tell(void* context, drmp3_int64* position) {
        const auto value = static_cast<PaddedMP3Input*>(context)->stream.tellg();
        if (value < 0) return DRMP3_FALSE;
        *position = static_cast<drmp3_int64>(value);
        return DRMP3_TRUE;
    }
};
} // namespace

// An anchor preserves Layer III reservoir history at a packet boundary. Filter
// history is rebuilt by decoding a short lead-in before the requested sample.
struct MP3Preparation {
    struct Anchor {
        std::uint64_t rawFrame, byte;
        int reservoir, freeFormatBytes;
        std::array<unsigned char, 4> header;
        std::array<unsigned char, 511> reservoirBytes;
    };
    std::filesystem::path path;
    std::filesystem::file_time_type modified;
    std::uint64_t encodedBytes = 0, frameCount = 0, paddedEnd = 0;
    unsigned rate = 0, channels = 0;
    std::vector<Anchor> anchors;
};

// Building an MP3 packet index decodes the whole file. A project with hundreds
// of MP3 stems repeated that, one file after another, on every opening. Keep
// the index on disk (macOS keeps its seek index with the waveform cache) and
// accept it only for the same path, size and modification time.
namespace mp3IndexCache {
constexpr char magic[8] = {'C', 'L', 'M', 'P', '3', 'I', 'X', '1'};
inline std::wstring identity(const std::filesystem::path& media) {
    std::error_code error;
    const auto canonical = std::filesystem::weakly_canonical(media, error);
    return (error ? media : canonical).wstring();
}
inline std::filesystem::path location(const std::wstring& media, std::uint64_t bytes, std::int64_t stamp) {
#if defined(_WIN32)
    const wchar_t* base = _wgetenv(L"LOCALAPPDATA");
    if (!base || !*base) return {};
    const auto key = media + L"|" + std::to_wstring(bytes) + L"|" + std::to_wstring(stamp);
    wchar_t name[40]{};
    std::swprintf(name, 40, L"%016llx.mp3index", static_cast<unsigned long long>(std::hash<std::wstring>{}(key)));
    return std::filesystem::path(base) / L"Hook Developer" / L"CatLive" / L"mp3index" / name;
#else
    (void)media; (void)bytes; (void)stamp;
    return {};
#endif
}
template <class T> bool get(std::istream& in, T& value) {
    return static_cast<bool>(in.read(reinterpret_cast<char*>(&value), sizeof value));
}
template <class T> void put(std::ostream& out, const T& value) {
    out.write(reinterpret_cast<const char*>(&value), sizeof value);
}
inline std::shared_ptr<MP3Preparation> load(const std::filesystem::path& media, std::uint64_t bytes,
                                            std::filesystem::file_time_type modified) {
    const auto name = identity(media);
    const std::int64_t stamp = modified.time_since_epoch().count();
    const auto file = location(name, bytes, stamp);
    if (file.empty()) return {};
    std::ifstream in(file, std::ios::binary);
    if (!in) return {};
    char head[8]{};
    std::uint64_t anchorSize = 0, storedBytes = 0, count = 0, nameLength = 0;
    std::int64_t storedStamp = 0;
    auto result = std::make_shared<MP3Preparation>();
    if (!in.read(head, 8) || std::memcmp(head, magic, 8) || !get(in, anchorSize) ||
        anchorSize != sizeof(MP3Preparation::Anchor) || !get(in, storedBytes) || storedBytes != bytes ||
        !get(in, storedStamp) || storedStamp != stamp || !get(in, result->paddedEnd) ||
        !get(in, result->frameCount) || !get(in, result->rate) || !get(in, result->channels) ||
        !get(in, count) || !get(in, nameLength) || count > 4096 || nameLength != name.size() ||
        result->frameCount == 0 || result->rate == 0 || result->channels == 0) return {};
    std::wstring storedName(static_cast<std::size_t>(nameLength), L'\0');
    if (!in.read(reinterpret_cast<char*>(storedName.data()), std::streamsize(nameLength * sizeof(wchar_t))) ||
        storedName != name) return {};
    result->anchors.resize(static_cast<std::size_t>(count));
    if (count && !in.read(reinterpret_cast<char*>(result->anchors.data()), std::streamsize(count * anchorSize)))
        return {};
    result->path = media;
    result->modified = modified;
    result->encodedBytes = bytes;
    return result;
}
inline void save(const MP3Preparation& prepared) {
    const auto name = identity(prepared.path);
    const std::int64_t stamp = prepared.modified.time_since_epoch().count();
    const auto file = location(name, prepared.encodedBytes, stamp);
    if (file.empty()) return;
    std::error_code error;
    std::filesystem::create_directories(file.parent_path(), error);
    if (error) return;
    auto temporary = file;
    temporary += L".tmp";
    {
        std::ofstream out(temporary, std::ios::binary | std::ios::trunc);
        if (!out) return;
        out.write(magic, 8);
        put(out, std::uint64_t(sizeof(MP3Preparation::Anchor)));
        put(out, prepared.encodedBytes);
        put(out, stamp);
        put(out, prepared.paddedEnd);
        put(out, prepared.frameCount);
        put(out, prepared.rate);
        put(out, prepared.channels);
        put(out, std::uint64_t(prepared.anchors.size()));
        put(out, std::uint64_t(name.size()));
        out.write(reinterpret_cast<const char*>(name.data()), std::streamsize(name.size() * sizeof(wchar_t)));
        if (!prepared.anchors.empty())
            out.write(reinterpret_cast<const char*>(prepared.anchors.data()),
                      std::streamsize(prepared.anchors.size() * sizeof(MP3Preparation::Anchor)));
        if (!out) { out.close(); std::filesystem::remove(temporary, error); return; }
    }
    std::filesystem::rename(temporary, file, error);
    if (error) std::filesystem::remove(temporary, error);
}
}

struct AudioFile::Impl {
    std::shared_ptr<const MP3Preparation> prepared;
    std::filesystem::path path;
    AudioFileInfo info;
    drwav wav{};
    drmp3 mp3{};
    const std::function<bool()>* cancellation = nullptr;
    struct ReadCancellation {
        Impl& decoder;
        ReadCancellation(Impl& value, const std::function<bool()>& stop) : decoder(value) {
            decoder.cancellation = stop ? &stop : nullptr;
        }
        ~ReadCancellation() { decoder.cancellation = nullptr; }
    };
    bool cancelled() const { return cancellation && (*cancellation)(); }
    void checkCancellation() const {
        if (cancelled()) throw std::runtime_error("Media read cancelled.");
    }
    std::unique_ptr<std::FILE, decltype(&std::fclose)> mp3Stream{nullptr, &std::fclose};
    std::unique_ptr<PaddedMP3Input> paddedMP3;
    drflac* flac = nullptr;
    bool wavOpen = false, mp3Open = false;
    bool truncatedWaveChunk = false;
    struct MP3Checkpoint {
        std::uint64_t frame = 0, rawFrame = 0, byte = 0;
        // Only persistent synthesis state; the decoder scratch contains transient
        // pointers and is deliberately excluded. No decoded song PCM is cached.
        float overlap[2][9 * 32]{}, qmf[15 * 2 * 32]{};
        int reservoir = 0, freeFormatBytes = 0;
        unsigned char header[4]{}, reservoirBytes[511]{};
    };
    struct MP3SeekIndex {
        std::mutex mutex;
        std::vector<MP3Checkpoint> points;
    };
    std::shared_ptr<MP3SeekIndex> mp3SharedIndex;
    std::vector<MP3Checkpoint> mp3Checkpoints;
    void shareMP3Index() {
        // Decoder workers may share exact synthesis checkpoints, never stream
        // handles or mutable decoding state. Lifetime follows open readers, so
        // closing a project releases its index rather than retaining song PCM.
        using Key = std::tuple<std::filesystem::path, std::uint64_t, std::filesystem::file_time_type>;
        static std::mutex mutex;
        static std::map<Key, std::weak_ptr<MP3SeekIndex>> indices;
        std::error_code error;
        const auto canonical = std::filesystem::weakly_canonical(path, error);
        if (error) return;
        const auto modified = std::filesystem::last_write_time(path, error);
        if (error) return;
        {
            std::lock_guard<std::mutex> guard(mutex);
            for (auto it=indices.begin(); it!=indices.end();)
                if (it->second.expired()) it=indices.erase(it); else ++it;
            auto &cached = indices[Key{canonical, info.encodedBytes, modified}];
            mp3SharedIndex = cached.lock();
            if (!mp3SharedIndex) {
                mp3SharedIndex = std::make_shared<MP3SeekIndex>();
                mp3SharedIndex->points = mp3Checkpoints;
                cached = mp3SharedIndex;
            }
        }
        refreshMP3Index();
    }
    void refreshMP3Index() {
        if (!mp3SharedIndex) return;
        std::lock_guard<std::mutex> guard(mp3SharedIndex->mutex);
        if (mp3SharedIndex->points.size() > mp3Checkpoints.size())
            mp3Checkpoints = mp3SharedIndex->points;
    }
    std::uint64_t mp3Position = 0, checkpointSpacing = 0;
    std::vector<float> scratch;
    std::vector<unsigned char> pcm8;
    std::uint64_t position = 0;

    ~Impl() {
        if (wavOpen) drwav_uninit(&wav);
        if (mp3Open) drmp3_uninit(&mp3);
        if (flac) drflac_close(flac);
    }

    static drwav_uint64 waveChunk(void* context, drwav_read_proc, drwav_seek_proc,
                                  void* stream, const drwav_chunk_header* header,
                                  drwav_container, const drwav_fmt*) {
        auto& self = *static_cast<Impl*>(context);
        drwav_int64 position = 0;
        // dr_wav intentionally tolerates truncated chunks by clamping them.
        // Preserve the original declaration before that repair so a damaged
        // song cannot silently acquire a different timeline length.
        if (self.wav.onTell && self.wav.onTell(stream, &position) && position >= 0 &&
            header->sizeInBytes != 0xffffffffU &&
            (static_cast<std::uint64_t>(position) > self.info.encodedBytes ||
             header->sizeInBytes > self.info.encodedBytes - static_cast<std::uint64_t>(position)))
            self.truncatedWaveChunk = true;
        return 0;
    }

    void openWave() {
#if defined(_WIN32)
        wavOpen = drwav_init_file_ex_w(&wav, path.c_str(), waveChunk, this, 0, nullptr) != 0;
#else
        wavOpen = drwav_init_file_ex(&wav, path.c_str(), waveChunk, this, 0, nullptr) != 0;
#endif
        if (!wavOpen) throw std::runtime_error("Invalid or unsupported WAV/AIFF audio.");
        info.format = wav.container == drwav_container_aiff ? AudioFileFormat::aiff : AudioFileFormat::wav;
        info.sampleRate = wav.sampleRate;
        info.channels = wav.channels;
        info.bitsPerSample = wav.bitsPerSample;
        info.validBitsPerSample = wav.fmt.validBitsPerSample ? wav.fmt.validBitsPerSample : wav.bitsPerSample;
        info.channelMask = wav.fmt.channelMask;
        info.frameCount = wav.totalPCMFrameCount;
        info.floatingPoint = wav.translatedFormatTag == DR_WAVE_FORMAT_IEEE_FLOAT;
        const auto bytesPerFrame = drwav_get_bytes_per_pcm_frame(&wav);
        if (truncatedWaveChunk || wav.dataChunkDataPos > info.encodedBytes ||
            wav.dataChunkDataSize > info.encodedBytes - wav.dataChunkDataPos)
            throw std::runtime_error("Truncated WAV/AIFF audio data.");
        if ((wav.translatedFormatTag == DR_WAVE_FORMAT_PCM || info.floatingPoint) &&
            (bytesPerFrame == 0 || info.frameCount > wav.dataChunkDataSize / bytesPerFrame))
            throw std::runtime_error("WAV/AIFF frame count exceeds its PCM data.");
    }

    MP3Checkpoint checkpoint(std::uint64_t frame) const {
        MP3Checkpoint point;
        point.frame = frame;
        point.rawFrame = mp3.currentPCMFrame;
        point.byte = mp3.streamCursor - mp3.dataSize;
        std::memcpy(point.overlap, mp3.decoder.mdct_overlap, sizeof point.overlap);
        std::memcpy(point.qmf, mp3.decoder.qmf_state, sizeof point.qmf);
        point.reservoir = mp3.decoder.reserv;
        point.freeFormatBytes = mp3.decoder.free_format_bytes;
        std::memcpy(point.header, mp3.decoder.header, sizeof point.header);
        std::memcpy(point.reservoirBytes, mp3.decoder.reserv_buf, sizeof point.reservoirBytes);
        return point;
    }

    bool restore(const MP3Checkpoint& point) {
        // Public stdio callbacks take signed 32-bit offsets. Advance in chunks
        // so recordings beyond 2 GiB keep their actual 64-bit file positions.
        if (!mp3.onSeek(mp3.pUserData, 0, DRMP3_SEEK_SET)) return false;
        auto remaining = point.byte;
        while (remaining) {
            const auto step = static_cast<int>(std::min<std::uint64_t>(remaining,
                static_cast<std::uint64_t>(std::numeric_limits<int>::max())));
            if (!mp3.onSeek(mp3.pUserData, step, DRMP3_SEEK_CUR)) return false;
            remaining -= static_cast<std::uint64_t>(step);
        }
        mp3.streamCursor = point.byte;
        mp3.dataConsumed = mp3.dataSize = 0;
        mp3.pcmFramesConsumedInMP3Frame = mp3.pcmFramesRemainingInMP3Frame = 0;
        mp3.currentPCMFrame = point.rawFrame;
        mp3.atEnd = DRMP3_FALSE;
        std::memcpy(mp3.decoder.mdct_overlap, point.overlap, sizeof point.overlap);
        std::memcpy(mp3.decoder.qmf_state, point.qmf, sizeof point.qmf);
        mp3.decoder.reserv = point.reservoir;
        mp3.decoder.free_format_bytes = point.freeFormatBytes;
        std::memcpy(mp3.decoder.header, point.header, sizeof point.header);
        std::memcpy(mp3.decoder.reserv_buf, point.reservoirBytes, sizeof point.reservoirBytes);
        mp3Position = point.frame;
        return true;
    }

    std::uint64_t readMP3(float* destination, std::uint64_t frames, bool saveCheckpoints = true) {
        std::uint64_t count = 0;
        while (count < frames) {
            checkCancellation();
            // Visit every compressed-frame boundary: changing rate or channels
            // inside one MP3 would invalidate its single timeline sample clock.
            const auto request = std::min<std::uint64_t>(frames - count,
                std::max<drmp3_uint32>(1, mp3.pcmFramesRemainingInMP3Frame));
            const auto got = drmp3_read_pcm_frames_f32(&mp3, request,
                destination ? destination + static_cast<std::size_t>(count) * info.channels : nullptr);
            if (mp3.mp3FrameSampleRate != info.sampleRate || mp3.mp3FrameChannels != info.channels)
                throw std::runtime_error("MP3 changes sample rate or channels inside the file.");
            count += got;
            mp3Position += got;
            // Keep exact synthesis state as the worker visits new audio. A
            // first Play only decodes the required prefix, not the entire song.
            if (saveCheckpoints && got && checkpointSpacing && mp3.pcmFramesRemainingInMP3Frame == 0 &&
                mp3Checkpoints.size() < 4096 &&
                mp3Position >= mp3Checkpoints.back().frame + checkpointSpacing) {
                mp3Checkpoints.push_back(checkpoint(mp3Position));
                if (mp3SharedIndex) {
                    std::lock_guard<std::mutex> guard(mp3SharedIndex->mutex);
                    if (mp3SharedIndex->points.size() < 4096 && mp3Checkpoints.back().frame > mp3SharedIndex->points.back().frame)
                        mp3SharedIndex->points.push_back(mp3Checkpoints.back());
                }
            }
            if (got != request) break;
        }
        return count;
    }

    bool advanceMP3To(std::uint64_t frame, bool exactSynthesis) {
        // The compressed-frame parser carries Layer III's bit reservoir while
        // skipping synthesis. Fully decode the final frames to restore MDCT
        // overlap and the synthesis filter before publishing any samples.
        constexpr std::uint64_t synthesisPreroll = 8192;
        constexpr std::uint64_t maximumFrame = 1152;
        const auto start = mp3Position;
        while (frame - mp3Position > synthesisPreroll + maximumFrame) {
            checkCancellation();
            const auto samples = drmp3_decode_next_frame_ex(&mp3, nullptr, nullptr, nullptr);
            if (samples == 0 || mp3.mp3FrameSampleRate != info.sampleRate ||
                mp3.mp3FrameChannels != info.channels) return false;
            mp3.currentPCMFrame += samples;
            mp3.pcmFramesConsumedInMP3Frame = mp3.pcmFramesRemainingInMP3Frame = 0;
            mp3Position = mp3.currentPCMFrame > mp3.delayInPCMFrames
                ? mp3.currentPCMFrame - mp3.delayInPCMFrames : 0;
        }
        const auto remaining = frame - mp3Position;
        return readMP3(nullptr, remaining, exactSynthesis && start == mp3Position) == remaining;
    }

    // Walk MPEG packets without PCM synthesis on the project-loading worker.
    // For untagged MP3 this same pass supplies the otherwise expensive length.
    std::uint64_t indexMP3(const std::filesystem::file_time_type modified) {
        auto result = std::make_shared<MP3Preparation>();
        result->path = path;
        result->modified = modified;
        result->encodedBytes = info.encodedBytes;
        result->paddedEnd = paddedMP3 ? paddedMP3->length : 0;
        result->rate = info.sampleRate;
        result->channels = info.channels;
        const auto knownLength = mp3.totalPCMFrameCount != DRMP3_UINT64_MAX;
        const auto declared = knownLength ? drmp3_get_pcm_frame_count(&mp3) : 0;
        if (!drmp3_seek_to_start_of_stream(&mp3)) throw std::runtime_error("Unable to index MP3 audio.");
        std::uint64_t raw = 0, stride = info.sampleRate, next = stride;
        while (const auto frames = drmp3_decode_next_frame_ex(&mp3, nullptr, nullptr, nullptr)) {
            checkCancellation();
            raw += frames;
            if (raw < next) continue;
            MP3Preparation::Anchor anchor{raw, mp3.streamCursor - mp3.dataSize,
                mp3.decoder.reserv, mp3.decoder.free_format_bytes, {}, {}};
            std::copy_n(mp3.decoder.header, anchor.header.size(), anchor.header.begin());
            std::copy_n(mp3.decoder.reserv_buf, anchor.reservoirBytes.size(), anchor.reservoirBytes.begin());
            result->anchors.push_back(anchor);
            if (result->anchors.size() == 4096) {
                for (size_t i = 0; i < 2048; ++i) result->anchors[i] = result->anchors[2*i + 1];
                result->anchors.resize(2048);
                stride *= 2;
            }
            next = raw + stride;
        }
        checkCancellation();
        result->frameCount = knownLength ? declared : raw;
        prepared = result;
        mp3IndexCache::save(*result);
        return result->frameCount;
    }

    void openMP3(bool prepareSeeking, bool indexPackets) {
        std::error_code error;
        const auto modified = std::filesystem::last_write_time(path, error);
        if (prepared && (error || prepared->path != path || prepared->encodedBytes != info.encodedBytes ||
                         prepared->modified != modified)) prepared.reset();
        if (!prepared && indexPackets && !error) prepared = mp3IndexCache::load(path, info.encodedBytes, modified);
#if defined(_WIN32)
        mp3Stream.reset(_wfopen(path.c_str(), L"rb"));
#else
        mp3Stream.reset(std::fopen(path.c_str(), "rb"));
#endif
        // A random MP3 seek may synthesize many frames from a cached checkpoint.
        // Measure file access inside the decoder, excluding that CPU time.
        const auto read = [](void* context, void* buffer, size_t bytes) -> size_t {
            auto& decoder = *static_cast<Impl*>(context);
            if (decoder.cancelled()) return 0;
            const audio::DiskIOActivity::Operation io(audio::diskIOActivity);
            return std::fread(buffer, 1, bytes, decoder.mp3Stream.get());
        };
        const auto seek = [](void* context, int offset, drmp3_seek_origin origin) -> drmp3_bool32 {
            auto& decoder = *static_cast<Impl*>(context);
            if (decoder.cancelled()) return DRMP3_FALSE;
            const audio::DiskIOActivity::Operation io(audio::diskIOActivity);
            return drmp3__on_seek_stdio(decoder.mp3Stream.get(), offset, origin);
        };
        const auto tell = [](void* context, drmp3_int64* position) -> drmp3_bool32 {
            return drmp3__on_tell_stdio(static_cast<Impl*>(context)->mp3Stream.get(), position);
        };
        mp3Open = !(prepared && prepared->paddedEnd) && mp3Stream && drmp3_init(&mp3, read, seek, tell, nullptr, this, nullptr);
        checkCancellation();
        if (!mp3Open) {
            mp3Stream.reset();
            auto input = std::make_unique<PaddedMP3Input>(path);
            input->cancellation = &cancellation;
            if (prepared && prepared->paddedEnd) input->length = prepared->paddedEnd;
            if (input->length || input->findAudioEnd(info.encodedBytes)) {
                mp3 = {};
                mp3Open = drmp3_init(&mp3, PaddedMP3Input::read, PaddedMP3Input::seek,
                                    PaddedMP3Input::tell, nullptr, input.get(), nullptr) != 0;
                if (mp3Open) paddedMP3 = std::move(input);
            }
        }
        if (!mp3Open) throw std::runtime_error("Invalid MP3 audio.");
        info.format = AudioFileFormat::mp3;
        info.sampleRate = mp3.sampleRate;
        info.channels = mp3.channels;
        if (prepared && (prepared->rate != info.sampleRate || prepared->channels != info.channels)) prepared.reset();
        const auto expected = prepared ? prepared->frameCount :
            indexPackets && !error ? indexMP3(modified) : drmp3_get_pcm_frame_count(&mp3);
        checkCancellation();
        info.frameCount = expected;
        validInfo(info);
        if (expected == 0) throw std::runtime_error("MP3 has no decodable audio frames.");
        if (!prepareSeeking) return;
        if (!drmp3_seek_to_pcm_frame(&mp3, 0))
            throw std::runtime_error("Unable to rewind MP3 audio.");
        // The compressed seek table does not preserve synthesis/bit-reservoir
        // history. Capture the real decoder state instead, at frame boundaries,
        // for sample-identical random access, progressively on this worker.
        // ~6.6 KiB per two seconds, capped to 4096 checkpoints per open reader.
        checkpointSpacing = std::max<std::uint64_t>(2 * info.sampleRate, expected / 4095 + 1);
        mp3Checkpoints.reserve(static_cast<std::size_t>(std::min<std::uint64_t>(4096, expected / checkpointSpacing + 2)));
        mp3Checkpoints.push_back(checkpoint(0));
        shareMP3Index();
    }

    void openFlac() {
#if defined(_WIN32)
        flac = drflac_open_file_w(path.c_str(), nullptr);
#else
        flac = drflac_open_file(path.c_str(), nullptr);
#endif
        if (!flac) throw std::runtime_error("Invalid FLAC audio.");
        info.format = AudioFileFormat::flac;
        info.sampleRate = flac->sampleRate;
        info.channels = flac->channels;
        info.bitsPerSample = info.validBitsPerSample = flac->bitsPerSample;
        info.frameCount = flac->totalPCMFrameCount;
        validInfo(info);
        if (info.frameCount == 0) {
            // A legal STREAMINFO block may leave length unspecified. Count
            // actual decoded frames on this worker instead of inventing time.
            std::vector<float> block(decodeBlock * info.channels);
            drflac_uint64 read = 0;
            while ((read = drflac_read_pcm_frames_f32(flac, decodeBlock, block.data())) != 0) {
                if (info.frameCount > std::numeric_limits<std::uint64_t>::max() - read)
                    throw std::runtime_error("FLAC frame count overflow.");
                info.frameCount += read;
            }
            // The decoder's seek clamp needs the measured count too when the
            // legal STREAMINFO total was initially unspecified.
            flac->totalPCMFrameCount = info.frameCount;
            if (!drflac_seek_to_pcm_frame(flac, 0))
                throw std::runtime_error("Unable to rewind FLAC audio.");
        }
    }

    void seek(std::uint64_t frame) {
        if (frame == position) return;
        // A failed seek may already have moved the underlying decoder. Never
        // reuse its previous logical position after an exception.
        position = unknownPosition;
        bool ok = false;
        if (wavOpen) ok = drwav_seek_to_pcm_frame(&wav, frame) != 0;
        else if (flac) ok = drflac_seek_to_pcm_frame(flac, frame) != 0;
        else if (mp3Open) {
            refreshMP3Index();
            const auto after = std::upper_bound(mp3Checkpoints.begin(), mp3Checkpoints.end(), frame,
                [](std::uint64_t at, const MP3Checkpoint& point) { return at < point.frame; });
            const auto& point = *std::prev(after);
            const auto* start = &point;
            MP3Checkpoint packet{};
            constexpr std::uint64_t leadIn = 8192;
            if (prepared && frame > leadIn) {
                const auto rawLimit = frame - leadIn + mp3.delayInPCMFrames;
                const auto anchorEnd = std::upper_bound(prepared->anchors.begin(), prepared->anchors.end(), rawLimit,
                    [](std::uint64_t sample, const MP3Preparation::Anchor& a) { return sample < a.rawFrame; });
                if (anchorEnd != prepared->anchors.begin()) {
                    const auto& a = *std::prev(anchorEnd);
                    if (a.rawFrame > point.rawFrame && a.rawFrame >= mp3.delayInPCMFrames) {
                        packet.rawFrame = a.rawFrame;
                        packet.frame = a.rawFrame - mp3.delayInPCMFrames;
                        packet.byte = a.byte;
                        packet.reservoir = a.reservoir;
                        packet.freeFormatBytes = a.freeFormatBytes;
                        std::copy(a.header.begin(), a.header.end(), packet.header);
                        std::copy(a.reservoirBytes.begin(), a.reservoirBytes.end(), packet.reservoirBytes);
                        start = &packet;
                    }
                }
            }
            ok = restore(*start) && advanceMP3To(frame, start == &point);
        }
        if (!ok) {
            position = unknownPosition;
            throw std::runtime_error("Unable to seek to PCM frame " + std::to_string(frame) + ".");
        }
        position = frame;
    }

    std::size_t decoded(float* destination, std::size_t frames) {
        const auto firstFrame = position;
        // Decoders advance before PCM validation. A rejected block must force
        // the next read to seek, including a retry at the same logical frame.
        position = unknownPosition;
        std::uint64_t count = 0;
        if (wavOpen && wav.translatedFormatTag == DR_WAVE_FORMAT_PCM && wav.bitsPerSample == 8) {
            // PCM8 silence is 128 in WAV (0 signed in AIFF). Map exactly to
            // zero; dr_wav's convenience converter instead spans -1 to +1.
            while (count < frames) {
                const auto request = std::min<std::uint64_t>(frames - count, decodeBlock);
                const auto got = drwav_read_pcm_frames(&wav, request, pcm8.data());
                for (std::uint64_t i = 0; i < got * info.channels; ++i)
                    destination[static_cast<std::size_t>(count * info.channels + i)] =
                        (static_cast<int>(pcm8[static_cast<std::size_t>(i)]) - 128) / 128.f;
                count += got;
                if (got != request) break;
            }
        }
        else if (wavOpen) count = drwav_read_pcm_frames_f32(&wav, frames, destination);
        else if (flac) count = drflac_read_pcm_frames_f32(flac, frames, destination);
        else if (mp3Open) count = readMP3(destination, frames);
        for (std::uint64_t i = 0; i < count * info.channels; ++i)
            if (!std::isfinite(destination[static_cast<std::size_t>(i)]))
                throw std::runtime_error("Audio contains non-finite PCM samples.");
        if (count != frames) {
            throw std::runtime_error("Audio ended before its declared PCM frame count.");
        }
        position = firstFrame + count;
        return static_cast<std::size_t>(count);
    }
};

AudioFile::AudioFile(const std::filesystem::path& path, const std::function<bool()>& cancelled)
    : AudioFile(path, true, cancelled, {}, false) {}
AudioFile::AudioFile(const std::filesystem::path& path, const std::function<bool()>& cancelled,
                     std::shared_ptr<const MP3Preparation> prepared)
    : AudioFile(path, true, cancelled, std::move(prepared), false) {}
AudioFile::AudioFile(const std::filesystem::path& path, bool prepareSeeking, const std::function<bool()>& cancelled,
                     std::shared_ptr<const MP3Preparation> prepared, bool indexPackets)
    : impl(std::make_unique<Impl>()) {
    const Impl::ReadCancellation cancellation(*impl, cancelled);
    impl->checkCancellation();
    impl->path = path;
    impl->prepared = std::move(prepared);
    impl->info.encodedBytes = std::filesystem::file_size(path);
    std::array<char, 16> header{};
    std::ifstream probe(path, std::ios::binary);
    if (!probe || !probe.read(header.data(), static_cast<std::streamsize>(header.size())))
        throw std::runtime_error("Unable to read audio file header.");
    if (starts(header, "RIFF", 4) || starts(header, "RIFX", 4) || starts(header, "RF64", 4) ||
        starts(header, "riff", 4) || starts(header, "FORM", 4)) impl->openWave();
    else if (starts(header, "fLaC", 4) || starts(header, "OggS", 4)) impl->openFlac();
    else if (starts(header, "ID3", 3) ||
             (static_cast<unsigned char>(header[0]) == 0xff &&
              (static_cast<unsigned char>(header[1]) & 0xe0) == 0xe0)) impl->openMP3(prepareSeeking, indexPackets);
    else throw std::runtime_error("Unsupported audio container.");
    validInfo(impl->info);
    if (!prepareSeeking) return;
    impl->scratch.resize(decodeBlock * impl->info.channels);
    if (impl->wavOpen && impl->wav.bitsPerSample == 8)
        impl->pcm8.resize(decodeBlock * impl->info.channels);
}
AudioFile::~AudioFile() = default;
const AudioFileInfo& AudioFile::info() const noexcept { return impl->info; }
const std::filesystem::path& AudioFile::path() const noexcept { return impl->path; }
AudioFileInfo AudioFile::inspect(const std::filesystem::path& path) { return AudioFile(path, false, {}, {}, false).info(); }
bool AudioFile::hasStoredMP3Index(const std::filesystem::path& path) {
    std::error_code error;
    const auto bytes = std::filesystem::file_size(path, error);
    if (error) return false;
    const auto modified = std::filesystem::last_write_time(path, error);
    return !error && mp3IndexCache::load(path, bytes, modified) != nullptr;
}
AudioFileInfo AudioFile::inspectForStreaming(const std::filesystem::path& path, std::shared_ptr<const MP3Preparation>& prepared) {
    AudioFile file(path, false, {}, {}, true);
    prepared = file.impl->prepared;
    return file.info();
}

std::size_t AudioFile::readInterleaved(std::uint64_t first, float* destination, std::size_t frames) {
    const auto channels = impl->info.channels;
    validBuffer(destination, channels, frames);
    if (frames == 0) return 0;
    const auto count = static_cast<std::size_t>(std::min<std::uint64_t>(frames,
        first < impl->info.frameCount ? impl->info.frameCount - first : 0));
    if (count != 0) {
        impl->seek(first);
        impl->decoded(destination, count);
    }
    std::fill(destination + count * channels, destination + frames * channels, 0.f);
    return count;
}

std::size_t AudioFile::readFrames(std::uint64_t first, float* const* destination,
                                 std::size_t destinationChannels, std::size_t frames,
                                 const std::function<bool()>& cancelled) {
    const Impl::ReadCancellation cancellation(*impl, cancelled);
    impl->checkCancellation();
    validBuffer(destination, destinationChannels, frames);
    if (frames == 0) return 0;
    const auto count = static_cast<std::size_t>(std::min<std::uint64_t>(frames,
        first < impl->info.frameCount ? impl->info.frameCount - first : 0));
    if (count != 0) impl->seek(first);
    const auto channels = impl->info.channels;
    for (std::size_t offset = 0; offset < count;) {
        impl->checkCancellation();
        const auto amount = std::min(decodeBlock, count - offset);
        impl->decoded(impl->scratch.data(), amount);
        for (std::size_t ch = 0; ch < std::min<std::size_t>(channels, destinationChannels); ++ch)
            if (destination[ch])
                for (std::size_t n = 0; n < amount; ++n)
                    destination[ch][offset + n] = impl->scratch[n * channels + ch];
        offset += amount;
    }
    for (std::size_t ch = 0; ch < destinationChannels; ++ch)
        if (destination[ch]) std::fill(destination[ch] + (ch < channels ? count : 0), destination[ch] + frames, 0.f);
    return count;
}

} // namespace catlive::native
