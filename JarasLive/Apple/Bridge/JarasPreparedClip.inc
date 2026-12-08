// Included by JarasEffects.mm. Only file playback uses this source; live inputs
// and plug-in routing stay on AVAudioEngine's existing graph.
#if TARGET_OS_OSX || TARGET_OS_IOS
// Keep history ready for live rate/pitch edits. Changed spectra use Apple's
// vectorized FFT on both Intel and ARM. The portable implementation remains
// available to Windows; the CatLive warmup optimizations below are opt-in.
#include "../../Core/Audio/CatLiveStretch.hpp"
#include <thread>
#include <mutex>
#include <condition_variable>
#include <chrono>
#include <deque>
#include <functional>
#include <optional>
#include <map>
#include <sys/stat.h>
#include "../../Core/Audio/SingleReaderSlots.hpp"
#include "../../Core/Audio/SequentialMediaFile.hpp"
#import <AudioToolbox/AudioToolbox.h>
#include "../../Core/Audio/RealtimeRunState.hpp"
#include "JarasRealtimeClock.hpp"
#include "../../Core/Audio/SharedRenderPool.hpp"

#include "JarasParallelPrepared.inc"
#include "JarasPreparedTiming.inc"

namespace {
// Counts owned PCM payloads once even when several pages/voices share them.
// These are control/decoder-side diagnostics, never a callback heap scan.
struct PreparedAudioMemory {
    static inline std::atomic<uint64_t> pcmBytes{0}, pcmBlocks{0}, readers{0}, caches{0}, stretchStates{0}, decodedReads{0};
    static inline std::atomic<uint64_t> missedSourceBlocks{0};
    static inline std::atomic<unsigned> foregroundReads{0}, foregroundStarts{0};
    static inline std::atomic<uint64_t> seekIndexQuietUntil{0};
    static bool startupPending() {
        return foregroundStarts.load(std::memory_order_acquire) != 0;
    }
    static bool foregroundReadPending() {
        return foregroundReads.load(std::memory_order_acquire) != 0;
    }
};
struct PreparedPCMBlock {
    int64_t first = 0;
    int count = 0;
    std::array<std::vector<float>, 2> samples;
    uint64_t ownedBytes = 0;
    PreparedPCMBlock() { PreparedAudioMemory::pcmBlocks.fetch_add(1, std::memory_order_relaxed); }
    ~PreparedPCMBlock() {
        PreparedAudioMemory::pcmBytes.fetch_sub(ownedBytes, std::memory_order_relaxed);
        PreparedAudioMemory::pcmBlocks.fetch_sub(1, std::memory_order_relaxed);
    }
};

// Preparation/workers only. Independent playheads share immutable decoded
// media, never their positions, loop ranges, effects or render-side leases.
// A copied track must not open another descriptor for every reserved voice.
// Feed Core Audio's RIFF and MPEG parsers through the same bounded byte
// window. A cold VBR MP3 seek scans packet headers from its last known offset;
// serving those tiny requests in RAM avoids a USB read for each group of packets.
struct PreparedDiskInput {
    explicit PreparedDiskInput(NSURL *url, AudioFileTypeID type) : bytes(url.fileSystemRepresentation), type(type) {}
    catlive::audio::SequentialMediaFile bytes;
    const AudioFileTypeID type;
    AudioFileID audioFile = nullptr;
    ExtAudioFileRef decoder = nullptr;
    const std::function<bool()> *cancelled = nullptr;
    bool shortReadAhead = false;
    struct SeekPoint { int64_t sample; uint64_t offset; };
    std::vector<SeekPoint> seekPoints;
    int64_t nextIndexSample = 0, indexStride = 0, length = 0;
    int64_t dataOffset = 0, primingFrames = 0;
    std::atomic<bool> indexPending{false}, packetWarmupPending{false};
    AudioStreamBasicDescription mp3Format{};
    bool completeMP3Index = false;
    std::array<unsigned char, 256> mp3Trailer{};
    bool trailerLoaded = false;
    bool decoderNeedsSeek = false;
    static inline std::atomic<uint64_t> indexedSeeks{0}, indexPoints{0}, persistedIndexLoads{0}, mp3WindowSeeks{0}, packetWarmups{0};
    ~PreparedDiskInput() {
        if (decoder) ExtAudioFileDispose(decoder);
        if (audioFile) AudioFileClose(audioFile);
    }
    static OSStatus read(void *context, SInt64 position, UInt32 count, void *data, UInt32 *actual) {
        *actual = 0;
        if (position < 0) return kAudioFilePositionError;
        auto &input = *static_cast<PreparedDiskInput *>(context);
        if (input.cancelled && (*input.cancelled)()) return kAudioFilePositionError;
        try {
            auto stop = [&] { return input.cancelled && (*input.cancelled)(); };
            const auto start = std::min<uint64_t>(uint64_t(position), input.bytes.size());
            const auto wanted = std::min<uint64_t>(count, input.bytes.size() - start);
            if (!wanted) return noErr;
            // The MP3 file parser probes the trailing tag and immediately returns
            // to the first packet. Keep that probe out of the streaming window.
            if (input.type == kAudioFileMP3Type && input.bytes.size() >= input.mp3Trailer.size() &&
                start >= input.bytes.size() - input.mp3Trailer.size()) {
                const auto tail = input.bytes.size() - input.mp3Trailer.size();
                if (!input.trailerLoaded)
                    input.trailerLoaded = input.bytes.readRange(tail, input.mp3Trailer.data(), input.mp3Trailer.size()) ==
                                          input.mp3Trailer.size();
                if (!input.trailerLoaded) return kAudioFileUnspecifiedError;
                memcpy(data, input.mp3Trailer.data() + (start - tail), wanted);
                *actual = UInt32(wanted);
                return noErr;
            }
            // CoreAudio reads headers and small chunks while it opens a file and seeks.
            // The requested byte count always takes precedence over this speculative hint.
            const size_t ahead = input.decoder ? 32 * 1024 : 4 * 1024;
            *actual = UInt32(input.bytes.readAt(position, data, count, stop, ahead, !input.shortReadAhead));
            if (*actual < std::min<uint64_t>(count, input.bytes.size() - start) && stop()) {
                *actual = 0;
                return kAudioFilePositionError;
            }
            return noErr;
        } catch (...) { return kAudioFileUnspecifiedError; }
    }
    static SInt64 size(void *context) {
        return SInt64(static_cast<PreparedDiskInput *>(context)->bytes.size());
    }
    // A sidecar points to a real Layer III packet. Feed packets to the native
    // converter directly, preserving the original file's gapless time base.
    // All I/O, parser state and PCM scratch below belong to a reader worker.
    struct IndexedMP3 {
        explicit IndexedMP3(PreparedDiskInput &source) : source(source) {}
        PreparedDiskInput &source;
        AudioConverterRef converter = nullptr;
        AVAudioPCMBuffer *__strong scratch = nil;
        std::array<unsigned char, 32 * 1024> data;
        std::array<AudioStreamPacketDescription, 32> packets;
        uint64_t byteBase = 0;
        size_t cursor = 0, end = 0;
        int64_t nextFrame = -1;
        uint64_t seekWindowEnd = 0;

        ~IndexedMP3() { if (converter) AudioConverterDispose(converter); }

        bool open(AVAudioFormat *format) {
            if (AudioConverterNew(&source.mp3Format, format.streamDescription, &converter) != noErr) return false;
            // There is no sample-rate conversion. Some Apple MP3 decoders
            // expose no priming-method property; the file's encoder delay
            // is accounted for explicitly when positioning below.
            const UInt32 priming = kConverterPrimeMethod_None;
            const auto status = AudioConverterSetProperty(converter, kAudioConverterPrimeMethod, sizeof(priming), &priming);
            if (status != noErr && status != kAudioConverterErr_PropertyNotSupported) return false;
            scratch = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:4096];
            return scratch != nil;
        }

        // ISO Layer III packet length. Unsupported free-format or a change of
        // stream format falls back to the file decoder for this read.
        size_t packetSize(const unsigned char *header) const {
            static constexpr unsigned rates[] = {44100, 48000, 32000};
            static constexpr unsigned bitrates[2][16] = {
                {0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0},
                {0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0}
            };
            const unsigned version = (header[1] >> 3) & 3, rateIndex = (header[2] >> 2) & 3;
            if (header[0] != 0xff || (header[1] & 0xe6) != 0xe2 || version == 1 || rateIndex == 3) return 0;
            const unsigned rate = rates[rateIndex] >> (version == 3 ? 0 : version == 2 ? 1 : 2);
            const unsigned kbps = bitrates[version == 3][header[2] >> 4];
            const unsigned channels = (header[3] >> 6) == 3 ? 1 : 2;
            if (!kbps || rate != source.mp3Format.mSampleRate || channels != source.mp3Format.mChannelsPerFrame ||
                (version == 3 ? 1152u : 576u) != source.mp3Format.mFramesPerPacket) return 0;
            return (version == 3 ? 144000u : 72000u) * kbps / rate + ((header[2] >> 1) & 1);
        }

        bool refill() {
            byteBase += cursor;
            end -= cursor;
            if (end) std::memmove(data.data(), data.data() + cursor, end);
            cursor = 0;
            auto stop = [&] { return source.cancelled && (*source.cancelled)(); };
            if (stop()) return false;
            // A random jump initially needs only the priming packets and a short PCM window.
            const size_t window = source.shortReadAhead ? 16 * 1024 : data.size();
            const size_t count = std::min(window, data.size() - end);
            const auto offset = byteBase + end;
            // The one-second index bounds both the MP3 reservoir history and
            // the first playable span. Read these neighboring packets together.
            const auto ahead = source.shortReadAhead && offset < seekWindowEnd
                ? size_t(std::min<uint64_t>(seekWindowEnd - offset, 96 * 1024)) : window;
            end += source.bytes.readAt(offset, data.data() + end, count, stop, ahead,
                                       !source.shortReadAhead, source.shortReadAhead);
            return !stop();
        }

        static OSStatus supply(AudioConverterRef, UInt32 *count, AudioBufferList *out,
                               AudioStreamPacketDescription **descriptions, void *context) {
            auto &self = *static_cast<IndexedMP3 *>(context);
            const auto requested = std::min<size_t>(*count, self.packets.size());
            *count = 0;
            // The largest legal Layer III packet is 1441 bytes. Refill only
            // between callbacks so every packet pointer stays valid.
            if (self.end - self.cursor < 1441 && self.byteBase + self.end < self.source.bytes.size()) {
                try { if (!self.refill()) return kAudioFilePositionError; }
                catch (...) { return kAudioFileUnspecifiedError; }
            }
            if (self.source.cancelled && (*self.source.cancelled)()) return kAudioFilePositionError;
            const auto start = self.cursor;
            while (*count < requested && self.cursor + 4 <= self.end) {
                const auto size = self.packetSize(self.data.data() + self.cursor);
                if (!size || size > self.end - self.cursor) break;
                self.packets[(*count)++] = {SInt64(self.cursor - start), 0, UInt32(size)};
                self.cursor += size;
            }
            out->mNumberBuffers = 1;
            out->mBuffers[0] = {self.source.mp3Format.mChannelsPerFrame, UInt32(self.cursor - start), self.data.data() + start};
            if (descriptions) *descriptions = self.packets.data();
            return *count || self.byteBase + self.end == self.source.bytes.size() ? noErr : kAudioFileInvalidPacketOffsetError;
        }

        bool output(AVAudioPCMBuffer *buffer, UInt32 count) {
            buffer.frameLength = count;
            UInt32 produced = count;
            return AudioConverterFillComplexBuffer(converter, supply, this, &produced, buffer.mutableAudioBufferList,
                                                   nullptr) == noErr && produced == count;
        }

        bool seek(const SeekPoint &point, int64_t target) {
            if (AudioConverterReset(converter) != noErr) return false;
            nextFrame = -1;
            byteBase = point.offset;
            cursor = end = 0;
            seekWindowEnd = 0;
            if (source.shortReadAhead) {
                const auto through = target + int64_t(source.mp3Format.mSampleRate * 0.5);
                const auto &points = source.seekPoints;
                const auto next = std::upper_bound(points.begin(), points.end(), through,
                    [](int64_t frame, const SeekPoint &entry) { return frame < entry.sample; });
                // Interpolate only the read-ahead size. Packet positioning still
                // starts at the exact verified index entry and parses every frame.
                if (next != points.begin()) {
                    const auto &left = *std::prev(next);
                    const auto rightFrame = next == points.end() ? source.length : next->sample;
                    const auto rightByte = next == points.end() ? source.bytes.size() : next->offset;
                    if (rightFrame > left.sample && rightByte >= left.offset) {
                        const double fraction = std::clamp(double(through - left.sample) / (rightFrame - left.sample), 0., 1.);
                        seekWindowEnd = left.offset + uint64_t((rightByte - left.offset) * fraction);
                    }
                }
            }
            const auto framesPerPacket = source.mp3Format.mFramesPerPacket;
            const auto targetRaw = target + source.primingFrames;
            auto packet = (point.sample + source.primingFrames) / framesPerPacket;
            // Skip complete packets by header length; decode enough preceding
            // packets to restore the bit reservoir and synthesis filters.
            const auto startPacket = targetRaw / framesPerPacket - 16;
            while (packet < startPacket) {
                if (end - cursor < 1441 && !refill()) return false;
                if (end - cursor < 4) return false;
                const auto size = packetSize(data.data() + cursor);
                if (!size || size > end - cursor) return false;
                cursor += size;
                ++packet;
            }
            for (auto skip = targetRaw - packet * framesPerPacket; skip > 0;) {
                const auto count = UInt32(std::min<int64_t>(skip, scratch.frameCapacity));
                if (!output(scratch, count)) return false;
                skip -= count;
            }
            return true;
        }
    };
    std::unique_ptr<IndexedMP3> indexedMP3;
    static AudioFileTypeID mediaType(NSURL *url) {
        NSString *ext = url.pathExtension.lowercaseString;
        AudioFileTypeID type = 0;
        if ([ext isEqualToString:@"wav"] || [ext isEqualToString:@"wave"]) type = kAudioFileWAVEType;
        else if ([ext isEqualToString:@"mp3"]) type = kAudioFileMP3Type;
        else if ([ext isEqualToString:@"flac"]) type = kAudioFileFLACType;
        else if ([ext isEqualToString:@"m4a"]) type = kAudioFileM4AType;
        else if ([ext isEqualToString:@"aac"]) type = kAudioFileAAC_ADTSType;
        // Core Audio advertises this container on systems that decode Ogg.
        else if ([ext isEqualToString:@"ogg"] || [ext isEqualToString:@"oga"] || [ext isEqualToString:@"opus"])
            type = AudioFileTypeID('Oggf');
        return type;
    }
    void configureIndex(int64_t frameCount, double sampleRate) {
        UInt32 size = sizeof(dataOffset);
        const auto status = AudioFileGetProperty(audioFile, kAudioFilePropertyDataOffset, &size, &dataOffset);
        if (status != noErr || dataOffset < 0) return;
        length = frameCount;
        indexStride = std::max<int64_t>(1, std::llround(sampleRate));
        AudioFilePacketTableInfo table{};
        size = sizeof(table);
        if (AudioFileGetProperty(audioFile, kAudioFilePropertyPacketTableInfo, &size, &table) == noErr)
            primingFrames = std::max<int64_t>(0, table.mPrimingFrames);
        indexPending.store(frameCount > 0);
    }
    static std::unique_ptr<PreparedDiskInput> open(AVAudioFile *file, int64_t frameCount, bool external) {
        NSURL *url = file.url;
        const auto type = mediaType(url);
        if (!url.isFileURL || !url.fileSystemRepresentation || !type) return {};
        try {
            auto input = std::make_unique<PreparedDiskInput>(url, type);
            // Interleaved stems have independent explicit windows. Keep kernel speculation
            // from pulling the following blocks of every USB file on the first header read.
            if (external) input->bytes.disableKernelReadAhead();
            const auto hint = type == kAudioFileWAVEType ? AudioFileTypeID(0) : type;
            if (AudioFileOpenWithCallbacks(input.get(), read, nullptr, size, nullptr, hint, &input->audioFile) != noErr ||
                ExtAudioFileWrapAudioFileID(input->audioFile, false, &input->decoder) != noErr ||
                ExtAudioFileSetProperty(input->decoder, kExtAudioFileProperty_ClientDataFormat,
                                        sizeof(AudioStreamBasicDescription), file.processingFormat.streamDescription) != noErr)
                return {};
            if (type != kAudioFileWAVEType) {
                const auto &sourceFormat = *file.fileFormat.streamDescription;
                if (type == kAudioFileMP3Type && sourceFormat.mFormatID == kAudioFormatMPEGLayer3 &&
                    sourceFormat.mSampleRate == file.processingFormat.sampleRate &&
                    (sourceFormat.mFramesPerPacket == 576 || sourceFormat.mFramesPerPacket == 1152))
                    input->mp3Format = sourceFormat;
                input->length = frameCount;
                input->packetWarmupPending.store(frameCount > 0);
                input->configureIndex(frameCount, file.processingFormat.sampleRate);
            }
            return input;
        } catch (...) { return {}; }
    }
    void loadSeekIndex(NSURL *peakCache, NSURL *media, double sampleRate) {
        if (!peakCache.fileSystemRepresentation || !media.fileSystemRepresentation || indexStride <= 0 || length <= 0) return;
        struct stat original{};
        if (stat(media.fileSystemRepresentation, &original) != 0) return;
        const int fd = ::open(peakCache.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
        if (fd < 0) return;
        struct Close { int fd; ~Close() { ::close(fd); } } close{fd};
        struct stat fields{};
        if (fstat(fd, &fields) != 0 || !S_ISREG(fields.st_mode) || fields.st_size < 104) return;
        std::array<uint64_t, 6> header{};
        std::array<uint64_t, 2> footer{};
        const auto end = fields.st_size - int64_t(sizeof(footer));
        if (::pread(fd, header.data(), sizeof(header), 0) != sizeof(header) ||
            ::pread(fd, footer.data(), sizeof(footer), end) != sizeof(footer) ||
            std::memcmp(header.data(), "JARASPK4", 8) || std::memcmp(footer.data(), "JARSEEK1", 8) ||
            header[1] != uint64_t(original.st_size) || header[4] != uint64_t(length)) return;
        double modified, rate;
        std::memcpy(&modified, &header[2], sizeof(modified));
        std::memcpy(&rate, &header[3], sizeof(rate));
        const double stamp = double(original.st_mtimespec.tv_sec) - 978307200.0 + original.st_mtimespec.tv_nsec * 1e-9;
        const uint64_t count = footer[1];
        if (!std::isfinite(modified) || std::abs(modified - stamp) > .002 || rate != sampleRate ||
            count == 0 || count < seekPoints.size() || count > uint64_t((length - 1) / indexStride + 1) ||
            count > uint64_t(end - 72) / sizeof(SeekPoint)) return;
        static_assert(sizeof(SeekPoint) == 16);
        std::vector<SeekPoint> points(count);
        const size_t size = points.size() * sizeof(SeekPoint);
        if (::pread(fd, points.data(), size, end - off_t(size)) != ssize_t(size)) return;
        int64_t previousSample = -1;
        uint64_t previousOffset = 0;
        for (const auto &point : points) {
            if (point.sample < 0 || point.sample >= length || point.sample % indexStride ||
                point.sample <= previousSample || (previousSample >= 0 && point.offset <= previousOffset) ||
                point.offset >= bytes.size()) return;
            previousSample = point.sample;
            previousOffset = point.offset;
        }
        seekPoints = std::move(points);
        if (count == uint64_t((length - 1) / indexStride + 1)) {
            indexPending.store(false);
            // Direct access covers this file, so a competing end-to-end USB
            // scan on selection would populate a packet map we never need.
            completeMP3Index = mp3Format.mFramesPerPacket != 0;
            if (completeMP3Index) {
                packetWarmupPending.store(false);
                // The explicit window already controls read-ahead. Random
                // packets from many stems should not trigger extra USB reads.
                bytes.disableKernelReadAhead();
            }
        }
        persistedIndexLoads.fetch_add(1, std::memory_order_relaxed);
    }
    bool warmPacketTable(AVAudioFormat *format, const std::function<bool()> &shouldCancel) {
        if (!packetWarmupPending.load() || shouldCancel()) return false;
        AVAudioPCMBuffer *probe = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:1];
        if (!probe) {
            packetWarmupPending.store(false);
            return false;
        }
        cancelled = &shouldCancel;
        auto end = ExtAudioFileSeek(decoder, std::max<int64_t>(0, length - 1));
        // The seek can succeed before the decoder fetches any packets. Force
        // the tail packet through the same decoder used by playback.
        if (end == noErr && !shouldCancel()) {
            AVAudioFrameCount frames = 1;
            probe.frameLength = frames;
            end = ExtAudioFileRead(decoder, &frames, probe.mutableAudioBufferList);
        }
        const bool resume = !shouldCancel();
        const auto reset = resume ? ExtAudioFileSeek(decoder, 0) : kAudioFilePositionError;
        cancelled = nullptr;
        // A cancelled seek may have changed Core Audio's internal cursor.
        // The next decoder read must establish the explicit requested frame.
        decoderNeedsSeek = reset != noErr;
        if (!resume || shouldCancel()) return false;
        packetWarmupPending.store(false);
        if (end != noErr || reset != noErr) return false;
        packetWarmups.fetch_add(1, std::memory_order_relaxed);
        return true;
    }
    // Core Audio retains its packet map on this same AudioFileID. Build it
    // while idle in small steps; a sparse copy also tells the byte reader
    // where to stage a seek. An estimate must never be used for exact PCM.
    void indexStep(const std::function<bool()> &shouldCancel) {
        if (!indexPending.load() || shouldCancel()) return;
        const auto sample = nextIndexSample;
        AudioFramePacketTranslation frame{};
        frame.mFrame = sample + primingFrames;
        UInt32 size = sizeof(frame);
        cancelled = &shouldCancel;
        const auto frameStatus = AudioFileGetProperty(audioFile, kAudioFilePropertyFrameToPacket, &size, &frame);
        AudioBytePacketTranslation packet{};
        packet.mPacket = frame.mPacket;
        size = sizeof(packet);
        const auto packetStatus = frameStatus == noErr
            ? AudioFileGetProperty(audioFile, kAudioFilePropertyPacketToByte, &size, &packet) : frameStatus;
        cancelled = nullptr;
        if (shouldCancel()) return;
        if (packetStatus != noErr) { indexPending.store(false); return; }
        if (!(packet.mFlags & kBytePacketTranslationFlag_IsEstimate) && packet.mByte >= 0 &&
            uint64_t(packet.mByte) + uint64_t(dataOffset) < bytes.size()) {
            if (seekPoints.empty() || sample > seekPoints.back().sample) {
                seekPoints.push_back({sample, uint64_t(packet.mByte) + uint64_t(dataOffset)});
                indexPoints.fetch_add(1, std::memory_order_relaxed);
            }
        }
        nextIndexSample += indexStride;
        if (nextIndexSample >= length) indexPending.store(false);
    }
    void stageIndexedSeek(int64_t frame, const std::function<bool()> &shouldCancel) {
        const auto at = std::upper_bound(seekPoints.begin(), seekPoints.end(), frame,
            [](int64_t target, const SeekPoint &point) { return target < point.sample; });
        if (at == seekPoints.begin()) return;
        const auto &nearest = *std::prev(at);
        // An old index entry provides no useful staging for a cold distant
        // destination. The decoder can extend its own packet map on demand.
        if (frame - nearest.sample > indexStride) return;
        try {
            std::array<unsigned char, 64 * 1024> block;
            // Leave room for MP3 bit-reservoir / AAC priming reads that
            // precede the selected packet.
            const auto start = nearest.offset > 16384 ? nearest.offset - 16384 : 0;
            if (bytes.readAt(start, block.data(), block.size(), shouldCancel, block.size(), !shortReadAhead))
                indexedSeeks.fetch_add(1, std::memory_order_relaxed);
        } catch (...) { /* Let the decoder return the ordinary read error. */ }
    }
    bool readIndexedMP3(int64_t first, AVAudioPCMBuffer *buffer, AVAudioFrameCount frames) {
        if (!mp3Format.mFramesPerPacket) return false;
        if (!indexedMP3 || indexedMP3->nextFrame != first) {
            if ((!completeMP3Index && !packetWarmupPending.load()) || seekPoints.empty()) return false;
            const auto anchor = first - 12 * int64_t(mp3Format.mFramesPerPacket);
            const auto after = std::upper_bound(seekPoints.begin(), seekPoints.end(), anchor,
                [](int64_t target, const SeekPoint &point) { return target < point.sample; });
            if (after == seekPoints.begin()) return false;
            const auto &point = *std::prev(after);
            if (point.offset <= uint64_t(dataOffset) || anchor - point.sample > indexStride) return false;
            if (!indexedMP3) {
                indexedMP3 = std::make_unique<IndexedMP3>(*this);
                if (!indexedMP3->open(buffer.format)) { indexedMP3.reset(); return false; }
            }
            try {
                if (!indexedMP3->seek(point, first)) { indexedMP3.reset(); return false; }
            } catch (...) { indexedMP3.reset(); return false; }
            mp3WindowSeeks.fetch_add(1, std::memory_order_relaxed);
            indexedSeeks.fetch_add(1, std::memory_order_relaxed);
        }
        const UInt32 count = UInt32(std::min<int64_t>(frames, length - first));
        if (!indexedMP3->output(buffer, count)) { indexedMP3.reset(); return false; }
        indexedMP3->nextFrame = first + count;
        return true;
    }
    OSStatus decode(int64_t first, AVAudioPCMBuffer *buffer, AVAudioFrameCount frames, const std::function<bool()> &shouldCancel, bool boundedRead) {
        struct ReadScope {
            PreparedDiskInput &input;
            ~ReadScope() { input.cancelled = nullptr; input.shortReadAhead = false; }
        } scope{*this};
        shortReadAhead = boundedRead;
        cancelled = &shouldCancel;
        if (!shouldCancel() && readIndexedMP3(first, buffer, frames)) {
            return noErr;
        }
        if (shouldCancel()) {
            buffer.frameLength = 0;
            return kAudioFilePositionError;
        }
        SInt64 cursor = 0;
        auto result = ExtAudioFileTell(decoder, &cursor);
        if (result == noErr && (decoderNeedsSeek || cursor != first)) {
            stageIndexedSeek(first, shouldCancel);
            result = shouldCancel() ? kAudioFilePositionError : ExtAudioFileSeek(decoder, first);
            decoderNeedsSeek = result != noErr;
        }
        if (shouldCancel()) result = kAudioFilePositionError;
        if (result == noErr) {
            buffer.frameLength = frames;
            result = ExtAudioFileRead(decoder, &frames, buffer.mutableAudioBufferList);
        }
        buffer.frameLength = result == noErr ? frames : 0;
        return result;
    }
};

struct PreparedPCMReader {
    AVAudioFile *__strong fallbackFile;
    AVAudioFormat *__strong format;
    NSURL *__strong url;
    int64_t length;
    UInt32 bytesPerFrame;
    std::unique_ptr<PreparedDiskInput> diskInput;
    bool external = false;
    uint64_t externalVolume = 0, externalLength = 0;
    std::mutex mutex;
    std::atomic<unsigned> waitingReads{0};
    std::map<int64_t, std::weak_ptr<const PreparedPCMBlock>> blocks;
    // Opportunistic seek reuse has one process-wide budget. Active source
    // pages pin their own PCM; retaining another 8 MiB per file here made a
    // large independent-stem project grow by gigabytes during playback.
    struct RecentBlocks {
        std::mutex mutex;
        using Block = std::shared_ptr<const PreparedPCMBlock>;
        std::deque<Block> blocks;
        std::deque<Block> onsets;
        size_t bytes = 0, onsetBytes = 0;
        static constexpr size_t limit = 16 * 1024 * 1024;
        static constexpr size_t onsetLimit = limit / 2;

        void trim() {
            while (bytes > limit) {
                bytes -= blocks.front()->ownedBytes;
                blocks.pop_front();
            }
        }
        void retain(Block block) {
            std::lock_guard<std::mutex> lock(mutex);
            bytes += block->ownedBytes;
            blocks.push_back(std::move(block));
            trim();
        }
        // Both queues share the same budget. Refill traffic can evict ordinary
        // PCM without discarding the first pages of every recently visited cue.
        void retainOnset(const Block &block) {
            std::lock_guard<std::mutex> lock(mutex);
            auto onset = std::find(onsets.begin(), onsets.end(), block);
            if (onset != onsets.end()) {
                std::rotate(onset, std::next(onset), onsets.end());
                return;
            }
            auto ordinary = std::find(blocks.rbegin(), blocks.rend(), block);
            if (ordinary != blocks.rend()) blocks.erase(std::next(ordinary).base());
            else bytes += block->ownedBytes; // Still held by a live voice.
            onsets.push_back(block);
            onsetBytes += block->ownedBytes;
            while (onsetBytes > onsetLimit) {
                onsetBytes -= onsets.front()->ownedBytes;
                blocks.push_back(std::move(onsets.front()));
                onsets.pop_front();
            }
            trim();
        }
        void clear() {
            std::lock_guard<std::mutex> lock(mutex);
            blocks.clear();
            onsets.clear();
            bytes = onsetBytes = 0;
        }
    };
    static RecentBlocks &recentBlocks() { static RecentBlocks value; return value; }
    explicit PreparedPCMReader(AVAudioFile *value)
        : format(value.processingFormat), url(value.url), length(value.length),
          bytesPerFrame(value.fileFormat.streamDescription->mBytesPerFrame) {
        id internalVolume = nil, ejectableVolume = nil, removableVolume = nil;
        if (url.isFileURL) {
            [url getResourceValue:&internalVolume forKey:NSURLVolumeIsInternalKey error:nullptr];
            // iPadOS can leave the internal flag unset for a USB-C drive; an
            // ejectable or removable volume is external media as well.
            if (![internalVolume isEqual:@NO]) {
                [url getResourceValue:&ejectableVolume forKey:NSURLVolumeIsEjectableKey error:nullptr];
                [url getResourceValue:&removableVolume forKey:NSURLVolumeIsRemovableKey error:nullptr];
            }
        }
        if ([internalVolume isEqual:@NO] || [ejectableVolume isEqual:@YES] || [removableVolume isEqual:@YES]) {
            struct stat status{};
            if (stat(url.fileSystemRepresentation, &status) == 0 && S_ISREG(status.st_mode) && status.st_size >= 4096) {
                external = true;
                externalVolume = uint64_t(status.st_dev);
                externalLength = uint64_t(status.st_size);
            }
        }
        diskInput = PreparedDiskInput::open(value, length, external);
        fallbackFile = diskInput ? nil : value;
        PreparedAudioMemory::readers.fetch_add(1, std::memory_order_relaxed);
    }
    ~PreparedPCMReader() { PreparedAudioMemory::readers.fetch_sub(1, std::memory_order_relaxed); }
    static std::shared_ptr<PreparedPCMReader> open(NSURL *url, NSURL *peakCache, NSError **error,
                                                   AVAudioFile *metadata = nil, bool independentFallback = false,
                                                   bool refreshExistingIndex = false) {
        static std::mutex registryMutex;
        static std::map<std::string, std::weak_ptr<PreparedPCMReader>> registry;
        std::string key = url.standardizedURL.absoluteString.UTF8String ?: "";
        struct stat status{};
        // A replaced/edited file at the same URL starts a fresh decoder. The
        // preceding immutable blocks remain alive for any existing readers.
        if (url.isFileURL && stat(url.fileSystemRepresentation, &status) == 0) {
            key += ":" + std::to_string(status.st_dev) + ":" + std::to_string(status.st_ino) +
                   ":" + std::to_string(status.st_size) + ":" + std::to_string(status.st_mtimespec.tv_sec) +
                   ":" + std::to_string(status.st_mtimespec.tv_nsec) + ":" + std::to_string(status.st_ctimespec.tv_sec) +
                   ":" + std::to_string(status.st_ctimespec.tv_nsec);
        }
        std::shared_ptr<PreparedPCMReader> existing;
        {
            std::lock_guard<std::mutex> lock(registryMutex);
            if (auto found = registry.find(key); found != registry.end()) existing = found->second.lock();
        }
        if (existing) {
            // A waveform migration can finish after this shared reader opens.
            // Refresh during reservation, outside the process-wide registry lock.
            if (refreshExistingIndex && peakCache && existing->diskInput && existing->diskInput->mp3Format.mFramesPerPacket &&
                existing->needsSeekIndex()) {
                std::lock_guard<std::mutex> lock(existing->mutex);
                if (!existing->diskInput->completeMP3Index)
                    existing->diskInput->loadSeekIndex(peakCache, url, existing->format.sampleRate);
            }
            return existing;
        }
        // USB metadata reads can stall. Keep independent media opens outside
        // the registry lock so a stalled device does not serialize warm-ups.
        AVAudioFile *file = metadata ?: [[AVAudioFile alloc] initForReading:url error:error];
        if (!file) return {};
        auto reader = std::make_shared<PreparedPCMReader>(file);
        if (reader->diskInput) reader->diskInput->loadSeekIndex(peakCache, url, reader->format.sampleRate);
        else if (metadata && independentFallback) {
            // The header remains shared with the graph. Only an exclusively
            // owned fallback may change framePosition during decoding.
            reader->fallbackFile = [[AVAudioFile alloc] initForReading:url error:error];
            if (!reader->fallbackFile) return {};
        }
        std::lock_guard<std::mutex> lock(registryMutex);
        for (auto it = registry.begin(); it != registry.end();) {
            if (it->second.expired()) it = registry.erase(it); else ++it;
        }
        if (auto existing = registry[key].lock()) return existing;
        registry[key] = reader;
        return reader;
    }
    void keepVolumeWarm() const {
#if TARGET_OS_OSX
        if (external) catlive::audio::SequentialMediaFile::keepWarmFile(url.fileSystemRepresentation, externalLength, externalVolume);
#endif
    }
    void refreshSeekIndex(NSURL *peakCache, const std::function<bool()> &cancelled) {
        if (!peakCache || !diskInput || !diskInput->mp3Format.mFramesPerPacket || !needsSeekIndex()) return;
        std::unique_lock<std::mutex> guard(mutex, std::try_to_lock);
        if (guard.owns_lock() && !cancelled()) diskInput->loadSeekIndex(peakCache, url, format.sampleRate);
    }
    void releaseReadWindow() {
        std::unique_lock<std::mutex> lock(mutex, std::try_to_lock);
        if (lock.owns_lock() && diskInput) diskInput->bytes.releaseWindow();
    }
    bool needsSeekIndex() const {
        return diskInput && (diskInput->indexPending.load(std::memory_order_relaxed) ||
                             diskInput->packetWarmupPending.load(std::memory_order_relaxed));
    }
    void extendSeekIndex(const std::function<bool()> &cancelled) {
        const auto shouldCancel = [&] {
            return PreparedAudioMemory::foregroundReadPending() || waitingReads.load(std::memory_order_relaxed) != 0 || cancelled();
        };
        if (JarasWaveformSeekIndexShouldYield()) return;
        if (!needsSeekIndex() || shouldCancel()) return;
        // Idle playback caches and reserved readers share this limit across
        // projects. A separate serial queue handles waveform sidecars.
        static dispatch_semaphore_t permits = dispatch_semaphore_create(TARGET_OS_OSX ? 2 : 1);
        if (dispatch_semaphore_wait(permits, DISPATCH_TIME_NOW) != 0) return;
        struct Release { ~Release() { dispatch_semaphore_signal(permits); } } release;
        std::unique_lock<std::mutex> lock(mutex, std::try_to_lock);
        if (lock.owns_lock() && diskInput) {
            if (diskInput->packetWarmupPending.load()) {
                const auto started = std::chrono::steady_clock::now();
                static const bool profile = getenv("CATLIVE_PROFILE_LAYOUT") && strcmp(getenv("CATLIVE_PROFILE_LAYOUT"), "1") == 0;
                if (diskInput->warmPacketTable(format, shouldCancel) && profile) {
                    const auto elapsed = std::chrono::steady_clock::now() - started;
                    NSLog(@"CATLIVE_PACKET_WARMUP file=%@ duration=%.2fms", url.lastPathComponent,
                          std::chrono::duration<double, std::milli>(elapsed).count());
                }
            } else diskInput->indexStep(shouldCancel);
        }
    }
    bool isBufferedWAV() const { return diskInput && diskInput->type == kAudioFileWAVEType; }
    int readBatchPages() const {
        return isBufferedWAV() && bytesPerFrame ? std::clamp(int(catlive::audio::mediaReadBytes / bytesPerFrame / blockFrames), 1, 16) : 16;
    }
    using Read = std::vector<std::shared_ptr<const PreparedPCMBlock>>;
    static constexpr int blockFrames = 4096;
    Read read(int64_t first, AVAudioFrameCount frames,
              NSError **error, bool background, bool &busy, bool residentOnly, const std::function<bool()> &cancelled, bool boundedRead = false) {
        struct ForegroundRead {
            bool active;
            explicit ForegroundRead(bool value) : active(value) {
                if (active) PreparedAudioMemory::foregroundReads.fetch_add(1, std::memory_order_relaxed);
            }
            ~ForegroundRead() {
                if (active) PreparedAudioMemory::foregroundReads.fetch_sub(1, std::memory_order_relaxed);
            }
        } foreground(!background && !residentOnly);
        std::unique_lock<std::mutex> lock(mutex, std::defer_lock);
        busy = false;
        if (background) {
            if (!lock.try_lock()) { busy = true; return {}; }
        } else {
            waitingReads.fetch_add(1, std::memory_order_relaxed);
            lock.lock();
            waitingReads.fetch_sub(1, std::memory_order_relaxed);
        }
        Read result;
        for (auto cursor = first; cursor < first + frames;) {
            auto it = blocks.upper_bound(cursor);
            if (it == blocks.begin()) break;
            --it;
            auto block = it->second.lock();
            if (!block || cursor >= block->first + block->count) break;
            cursor = block->first + block->count;
            result.push_back(std::move(block));
        }
        if (!result.empty() || residentOnly) return result;
        if (cancelled() || first >= length) return {};
        frames = AVAudioFrameCount(std::min<int64_t>(frames, length - first));
        // Decode only the hole. A following live page may belong to an
        // earlier cue or to another voice sharing this reader.
        for (auto next = blocks.upper_bound(first); next != blocks.end() && next->first < first + frames; ++next) {
            if (!next->second.expired()) {
                frames = AVAudioFrameCount(next->first - first);
                break;
            }
        }
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:frames];
        if (!buffer) return {};
        PreparedAudioMemory::decodedReads.fetch_add(1, std::memory_order_relaxed);
        if (diskInput) {
            const auto status = diskInput->decode(first, buffer, frames, cancelled, boundedRead);
            if (status != noErr) {
                if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
                return {};
            }
            if (buffer.frameLength == 0 && !isBufferedWAV() && !cancelled()) {
                // An interrupted compressed seek can leave a decoder at EOF
                // even for an in-range frame. Retry with a fresh decoder off
                // the render thread before reporting unavailable media.
                diskInput->decoderNeedsSeek = true;
                AVAudioFile *fresh = [[AVAudioFile alloc] initForReading:url error:error];
                if (fresh && [format isEqual:fresh.processingFormat] && !cancelled()) {
                    fresh.framePosition = first;
                    [fresh readIntoBuffer:buffer frameCount:frames error:error];
                }
            }
        } else {
            const catlive::audio::DiskIOActivity::Operation read(catlive::audio::diskIOActivity);
            if (fallbackFile.framePosition != first) fallbackFile.framePosition = first;
            if (![fallbackFile readIntoBuffer:buffer frameCount:frames error:error]) return {};
        }
        if (cancelled()) return {};
        if (buffer.frameLength == 0 || buffer.format.channelCount == 0 || !buffer.floatChannelData) {
            if (error) *error = [NSError errorWithDomain:@"CatLive.PreparedAudio" code:3
                userInfo:@{NSLocalizedDescriptionKey:@"Could not decode source audio"}];
            return {};
        }
        const auto channels = buffer.format.channelCount;
        const auto stride = buffer.stride;
        const auto data = buffer.floatChannelData;
        // Batch physical reads, but own each page separately. Retaining one
        // wanted page must not pin every expired sample from its whole batch.
        for (int offset = 0; offset < int(buffer.frameLength); offset += blockFrames) {
            auto block = std::make_shared<PreparedPCMBlock>();
            block->first = first + offset;
            block->count = std::min(blockFrames, int(buffer.frameLength) - offset);
            for (unsigned channel = 0; channel < std::min(2u, channels); ++channel) {
                const float *input = data[channel] + offset * stride;
                auto &output = block->samples[channel];
                if (stride == 1) output.assign(input, input + block->count);
                else {
                    output.resize(block->count);
                    for (int n = 0; n < block->count; ++n) output[n] = input[n * stride];
                }
            }
            for (const auto &channel : block->samples) block->ownedBytes += channel.capacity() * sizeof(float);
            PreparedAudioMemory::pcmBytes.fetch_add(block->ownedBytes, std::memory_order_relaxed);
            blocks[block->first] = block;
            recentBlocks().retain(block);
            result.push_back(std::move(block));
        }
        if (blocks.size() > 128) {
            for (auto entry = blocks.begin(); entry != blocks.end();) {
                if (entry->second.expired()) entry = blocks.erase(entry); else ++entry;
            }
        }
        return result;
    }
};

struct PreparedPCMPage {
    int64_t first = 0;
    int count = 0;
    std::shared_ptr<const PreparedPCMBlock> block;
    std::array<const float *, 2> samples{};
};

struct PreparedPCMCache {
    // High rates/speeds can use more slots; ordinary sources retain only their
    // current sliding window, not every page they previously passed through.
    static constexpr int pageSize = PreparedPCMReader::blockFrames, pageCount = 512;
    std::shared_ptr<PreparedPCMReader> reader;
    const std::shared_ptr<PreparedTimingState> timing;
    std::atomic<uint64_t> generation{0};
    NSURL *__strong url;
    int64_t length;
    double sampleRate;
    std::mutex decoder;
    using Pages = catlive::audio::SingleReaderSlots<PreparedPCMPage, pageCount>;
    Pages pages;
    std::atomic<double> requested{0}, loopStart{0}, loopEnd{0};
    std::atomic<bool> active{false}, warming{false}, urgentPoll{false};
    int prerollPages = 0; // Decoder lock only.
    std::atomic<bool> releaseRequested{false};
    std::atomic<std::int64_t> pauseUntil{0};
    std::atomic<int> lookaheadPages{6};
    // Written during preparation, then owned by the cache worker under decoder.
    std::optional<double> progressiveStartFrame;
    std::atomic<double> minimumAheadFrames{0};
    // Contiguous PCM coverage on the unwrapped source clock. Only the
    // producer publishes it, so dispatch never borrows a render-side lease.
    std::atomic<double> bufferedThrough{0};
    std::atomic<bool> fullReserveReady{false};
    std::chrono::steady_clock::time_point retryAfter{}; // Decoder lock only.
    struct Request {
        double frame, loopStart, loopEnd;
        int pages;
        bool operator==(const Request &other) const {
            return frame == other.frame && loopStart == other.loopStart &&
                   loopEnd == other.loopEnd && pages == other.pages;
        }
    };
    // Decoder lock only. A completed request owns all its wanted pages until
    // another prefetch changes this cache; there is no external page eviction.
    std::optional<Request> readyRequest;
    std::optional<Request> bufferedRequest;
    enum class Prefetch { ready, buffered, pending, busy, cancelled, failed };

    explicit PreparedPCMCache(std::shared_ptr<PreparedPCMReader> value,
                              std::shared_ptr<PreparedTimingState> clock = {})
        : reader(std::move(value)), timing(std::move(clock)), url(reader->url),
          length(reader->length), sampleRate(reader->format.sampleRate) {
        PreparedAudioMemory::caches.fetch_add(1, std::memory_order_relaxed);
    }
    ~PreparedPCMCache() { PreparedAudioMemory::caches.fetch_sub(1, std::memory_order_relaxed); }
    explicit PreparedPCMCache(AVAudioFile *f) : PreparedPCMCache(std::make_shared<PreparedPCMReader>(f)) {}
    static std::int64_t clockMillis() {
        return std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
    }
    bool generationCurrent() const {
        return !timing || timing->seekGeneration.load(std::memory_order_acquire) == generation.load();
    }
    int startupPages(double pageOffset = 0) const {
        if (reader->external) {
            // For PCM, several pages fit in a single sequential device read.
            // Keep enough of that read for the other stems to take their turn.
            const int fullPages = reader->isBufferedWAV() ? std::clamp(reader->readBatchPages(), 3, 5) : 3;
            // A partial first page cannot count toward the full reserve after the cursor.
            return fullPages + (pageOffset > 0 ? 1 : 0);
        }
        return reader->diskInput && reader->diskInput->type == kAudioFileMP3Type ? 2 : 1;
    }
    bool nearlyEmpty() const {
        return bufferedThrough.load(std::memory_order_relaxed) - requested.load(std::memory_order_relaxed) <= 2 * pageSize;
    }
    bool needsUrgentRefill() const {
        const auto position = requested.load(std::memory_order_relaxed);
        const auto through = bufferedThrough.load(std::memory_order_relaxed);
        const auto watermark = minimumAheadFrames.load(std::memory_order_relaxed);
        return position + watermark > through;
    }
    bool needsPreroll() const { return warming.load() && generationCurrent(); }
    std::atomic<bool> allowIdleSeekIndex{true};
    bool needsSeekIndex() const {
        return !PreparedAudioMemory::startupPending() && allowIdleSeekIndex.load() && timing && timing->transportIdle.load() &&
               generationCurrent() && reader->needsSeekIndex();
    }
    bool needsPauseWarmth() const {
        return !PreparedAudioMemory::startupPending() && reader->external && generationCurrent() && (timing ? timing->transportIdle.load() :
            pauseUntil.load(std::memory_order_relaxed) > clockMillis());
    }
    void markPaused() {
        warming.store(false);
        if (active.exchange(false) && reader->external)
            pauseUntil.store(clockMillis() + std::chrono::duration_cast<std::chrono::milliseconds>(
                catlive::audio::mediaPauseWarmth).count(), std::memory_order_relaxed);
    }
    double wrapped(double frame) const {
        const double start = loopStart.load(), end = loopEnd.load();
        if (end > start && frame >= start) return start + std::fmod(frame - start, end - start);
        return frame;
    }
    const PreparedPCMPage* pageAt(int64_t first, const Pages::Lease& lease) const {
        for (size_t i=0;i<pageCount;++i) {
            const auto* page=lease.get(i);
            if(page && page->first==first)return page;
        }
        return nullptr;
    }
    const PreparedPCMPage* producerPageAt(int64_t first) const {
        for(size_t i=0;i<pageCount;++i) {
            const auto* page=pages.producerView(i);
            if(page && page->first==first)return page;
        }
        return nullptr;
    }
    Prefetch prefetch(int count, NSError **error = nullptr, bool background = false, bool residentOnly = false,
                     std::optional<uint64_t> queuedGeneration = {}, bool queuedActive = false) {
        // A new cue invalidates speculative jobs immediately. A committed
        // head can still be audible while a quantized jump or subplay is
        // pending, so keep that head supplied until it is actually retired.
        const auto valid = [&] {
            if (queuedGeneration && generation.load() != *queuedGeneration) return false;
            if (queuedActive) return active.load();
            return generationCurrent();
        };
        if (!valid()) return Prefetch::cancelled;
        // A slow decoder/preparation must not make every other stem wait behind
        // its mutex. The callback never takes this lock or performs file I/O.
        std::unique_lock<std::mutex> lock(decoder, std::defer_lock);
        if (background) {
            if (!lock.try_lock()) return Prefetch::busy;
            if (!active.load() && !warming.load()) return Prefetch::ready;
        } else {
            lock.lock();
            retryAfter = {};
        }
        const bool preroll = background && !active.load();
        const bool startup = background && PreparedAudioMemory::startupPending();
        if (startup && preroll) return Prefetch::busy;
        // During a new Play/Seek, extend each running source just beyond its
        // startup buffer before competing for a full look-ahead window.
        const double position = requested.load(std::memory_order_relaxed);
        const int fullWindow = lookaheadPages.load(std::memory_order_relaxed);
        const int onsetWindow = std::max(2, startupPages() + (reader->external ? 2 : 1));
        int rollingWindow = fullWindow;
        if (background && !preroll && progressiveStartFrame) {
            // A short visit to a new position should not read three seconds per stem.
            // Keep a safety margin, then grow the reserve as this head actually plays.
            double played = position - *progressiveStartFrame;
            if (played < 0) played += std::max(0.0, loopEnd.load() - loopStart.load());
            rollingWindow = catlive::audio::seekReadAheadPages(played, sampleRate, pageSize, onsetWindow, fullWindow);
            if (rollingWindow == fullWindow) progressiveStartFrame.reset();
        }
        const int target = !background ? count : preroll ? prerollPages :
            startup ? std::min(rollingWindow, onsetWindow) : rollingWindow;
        const auto done = [&](Prefetch result) {
            if (preroll) warming.store(false);
            return result;
        };
        const auto cancelled = [&] {
            return !valid() || (preroll && (!warming.load() || PreparedAudioMemory::startupPending()));
        };
        const auto interrupted = [&] {
            if (preroll && valid() && warming.load()) return Prefetch::busy;
            return done(Prefetch::cancelled);
        };
        if (cancelled()) return interrupted();
        const Request request{position, loopStart.load(), loopEnd.load(), std::min(target, pageCount)};
        if (readyRequest && *readyRequest == request && (background || !progressiveStartFrame)) {
            // A reader may have kept old payloads alive during the final
            // publication. Reclaim them after quiescence even on a cache hit.
            if (pages.retiredCount() != 0) pages.collectRetired();
            return done(Prefetch::ready);
        }
        if (background && !preroll && bufferedRequest && *bufferedRequest == request) {
            pages.collectRetired();
            return Prefetch::buffered;
        }
        // A different request can evict pages before returning pending/failed.
        // Never let a later seek reuse the earlier request's readiness claim.
        readyRequest.reset();
        bufferedRequest.reset();
        if (background && std::chrono::steady_clock::now() < retryAfter) return Prefetch::busy;
        // Physical pages on opposite sides of a loop can have the same ring
        // index. Keep the whole lookahead set resident instead of letting one
        // side evict the other (also handles loops not aligned to page edges).
        std::array<int64_t, pageCount> wanted{};
        int wantedCount = 0;
        const auto wantedEnd = [&] { return wanted.begin() + wantedCount; };
        const auto contains = [&](int64_t first) {
            return std::find(wanted.begin(), wantedEnd(), first) != wantedEnd();
        };
        const double start = request.loopStart, end = request.loopEnd;
        double frame = request.frame;
        if (end > start && frame >= start) frame = start + std::fmod(frame - start, end - start);
        for (int i = 0; i < request.pages; ++i) {
            const int64_t first = int64_t(std::max(0., frame)) / pageSize * pageSize;
            if (first >= length || contains(first)) break;
            wanted[wantedCount++] = first;
            const double next = double(first + pageSize);
            frame = end > start && next >= end ? start : next;
        }
        const auto publishCoverage = [&] {
            double available = 0;
            int covered = 0;
            double next = request.frame;
            if (end > start && next >= start) next = start + std::fmod(next - start, end - start);
            for (; covered < wantedCount; ++covered) {
                const auto *page = producerPageAt(wanted[covered]);
                if (!page) break;
                const double pageEnd = page->first + page->count;
                const double stop = end > start && next < end ? std::min(pageEnd, end) : pageEnd;
                available += std::max(0., stop - next);
                next = end > start && stop >= end ? start : stop;
            }
            const bool fullyBuffered = covered == wantedCount &&
                (end > start ? contains(int64_t(next) / pageSize * pageSize) : next >= length);
            bufferedThrough.store(fullyBuffered ? std::numeric_limits<double>::infinity() : request.frame + available,
                                  std::memory_order_relaxed);
            return std::pair{available, covered};
        };
        if (background && !preroll) {
            const auto [available, covered] = publishCoverage();
            const double watermark = rollingWindow < fullWindow
                ? request.pages * pageSize * 0.65
                : std::max(request.pages * pageSize * 0.6, minimumAheadFrames.load());
            if (covered < wantedCount && available >= watermark) {
                // Refill in useful batches at the low watermark, rather than
                // reading one missing page for every source at every page edge.
                bufferedRequest = request;
                if (!startup && rollingWindow == fullWindow) fullReserveReady.store(true, std::memory_order_release);
                pages.collectRetired();
                return Prefetch::buffered;
            }
        }
        int decoded = 0;
        const int normalBatch = reader->readBatchPages();
        const int batchLimit = startup ? std::min(reader->external ? 3 : 1, normalBatch) : normalBatch;
        for (int i = 0; i < wantedCount; ++i) {
            if (cancelled()) return interrupted();
            const auto first = wanted[i];
            if (producerPageAt(first)) continue;
            if (background) {
                if (!active.load() && !warming.load()) return Prefetch::ready;
                // One bounded read per stem per pass keeps refills fair.
                if (decoded != 0) {
                    publishCoverage();
                    return Prefetch::pending;
                }
            }
            // Amortize storage/decoder latency over a contiguous read inside
            // the retained window. Reading beyond it and retiring that tail
            // immediately forces the next MP3 refill to seek backwards through
            // samples we already decoded. The low watermark batches refills
            // without discarding that sequential decoder progress.
            std::array<size_t, 16> slots{};
            int batchPages = 0;
            for (int pageIndex = 0; pageIndex < batchLimit; ++pageIndex) {
                const int64_t pageFirst = first + int64_t(pageIndex) * pageSize;
                if (pageFirst >= length || !contains(pageFirst) || producerPageAt(pageFirst) ||
                    (pageIndex > 0 && end > start && pageFirst >= end)) break;
                size_t slot = 0;
                for (; slot < pageCount; ++slot) {
                    if (std::find(slots.begin(), slots.begin() + batchPages, slot) != slots.begin() + batchPages) continue;
                    const auto* page = pages.producerView(slot);
                    if (!page || !contains(page->first)) break;
                }
                if (slot == pageCount) break;
                slots[batchPages++] = slot;
            }
            if (batchPages == 0) return done(Prefetch::failed);
            const auto readFrames = AVAudioFrameCount(batchPages * pageSize);
            if (cancelled()) return interrupted();
            bool readerBusy = false;
            const auto blocks = reader->read(first, readFrames, error, background || residentOnly, readerBusy, residentOnly,
                                             cancelled, progressiveStartFrame.has_value());
            if (cancelled()) return interrupted();
            if (readerBusy) return Prefetch::busy;
            if (blocks.empty()) {
                if (residentOnly) return Prefetch::busy;
                // An unavailable/cloud-backed file cannot consume every pass
                // with repeated failing reads while healthy tracks need PCM.
                retryAfter = std::chrono::steady_clock::now() + std::chrono::milliseconds(100);
                return done(Prefetch::failed);
            }
            for (int pageIndex = 0; pageIndex < batchPages; ++pageIndex) {
                const auto pageFirst = first + pageIndex * pageSize;
                const auto found = std::find_if(blocks.begin(), blocks.end(), [pageFirst](const auto &block) {
                    return pageFirst >= block->first && pageFirst < block->first + block->count;
                });
                if (found == blocks.end()) break;
                const auto &block = *found;
                const int offset = int(pageFirst - block->first);
                auto page = std::make_unique<PreparedPCMPage>();
                page->first = pageFirst;
                page->count = std::min(pageSize, block->count - offset);
                page->block = block;
                page->samples[0] = block->samples[0].data() + offset;
                // Both outputs can read the same immutable mono payload.
                page->samples[1] = block->samples[1].empty() ? page->samples[0] : block->samples[1].data() + offset;
                pages.publish(slots[pageIndex], std::move(page));
            }
            ++decoded;
        }
        if (!residentOnly && !startup) for (size_t slot = 0; slot < pageCount; ++slot) {
            const auto *page = pages.producerView(slot);
            if (page && !contains(page->first)) pages.publish(slot, nullptr);
        }
        pages.collectRetired();
        publishCoverage();
        if (!background && progressiveStartFrame) {
            for (int i = 0; i < wantedCount; ++i) {
                if (const auto *page = producerPageAt(wanted[i]))
                    PreparedPCMReader::recentBlocks().retainOnset(page->block);
            }
        }
        readyRequest = request;
        if (background && !preroll && !startup && rollingWindow == fullWindow)
            fullReserveReady.store(true, std::memory_order_release);
        return done(Prefetch::ready);
    }
    bool collectIdlePages() {
        std::unique_lock<std::mutex> lock(decoder, std::try_to_lock);
        if (!lock.owns_lock()) return false;
        if (!releaseRequested.load()) return true;
        if (active.load()) { releaseRequested.store(false); return true; }
        readyRequest.reset(); bufferedRequest.reset();
        for (size_t slot = 0; slot < pageCount; ++slot)
            if (pages.producerView(slot)) pages.publish(slot, nullptr);
        pages.collectRetired();
        if (reader.use_count() == 1) reader->releaseReadWindow();
        releaseRequested.store(pages.retiredCount() != 0);
        return !releaseRequested.load();
    }
    void releaseIdlePages() {
        warming.store(false);
        active.store(false);
        releaseRequested.store(true);
    }

};

class PreparedPCMWorkers {
    using Clock = std::chrono::steady_clock;
    struct Entry {
        std::weak_ptr<PreparedPCMCache> cache;
        bool claimed = false;
        Clock::time_point nextPoll{};
        explicit Entry(const std::shared_ptr<PreparedPCMCache> &source) : cache(source) {}
    };
    enum class Work { criticalRefill, urgentRefill, refill, release, preroll, keepWarm, seekIndex };
    struct Job {
        std::shared_ptr<Entry> entry;
        std::shared_ptr<PreparedPCMCache> cache;
        Work kind;
        uint64_t generation;
        bool refillsActiveSource() const { return kind <= Work::refill; }
    };

    std::mutex mutex;
    std::condition_variable wake;
    bool closing = false;
    std::vector<std::shared_ptr<Entry>> entries;
    size_t cursor = 0;
    unsigned activeRefills = 0;
    std::array<std::thread, 8> threads;

    // Claim a single source at a time in rotating order. Workers previously
    // each scanned the same list, so a short startup could repeatedly leave
    // the last sources waiting behind long reads at the front.
    std::optional<Job> nextJob(Clock::time_point now) {
        entries.erase(std::remove_if(entries.begin(), entries.end(), [](const auto &entry) {
            return !entry->claimed && entry->cache.expired();
        }), entries.end());
        if (entries.empty()) return {};
        std::optional<Job> best;
        size_t nextCursor = cursor;
        for (size_t offset = 0; offset < entries.size(); ++offset) {
            const size_t index = (cursor + offset) % entries.size();
            const auto &entry = entries[index];
            if (entry->claimed) continue;
            auto cache = entry->cache.lock();
            if (!cache || (entry->nextPoll > now && !cache->urgentPoll.load())) continue;
            Work kind;
            if (cache->active.load()) {
                if (PreparedAudioMemory::startupPending() && activeRefills >= 2) continue;
                if (cache->nearlyEmpty()) kind = Work::criticalRefill;
                else kind = cache->needsUrgentRefill() ? Work::urgentRefill : Work::refill;
            }
            else if (cache->releaseRequested.load()) kind = Work::release;
            else if (!PreparedAudioMemory::startupPending() && cache->needsPreroll()) kind = Work::preroll;
            else if (cache->needsSeekIndex()) kind = Work::seekIndex;
            else if (cache->needsPauseWarmth()) kind = Work::keepWarm;
            else continue;
            if (best && best->kind <= kind) continue;
            const auto generation = cache->generation.load();
            best = Job{entry, std::move(cache), kind, generation};
            nextCursor = index + 1;
            if (kind == Work::criticalRefill) break;
        }
        if (best) {
            best->entry->claimed = true;
            if (best->refillsActiveSource()) ++activeRefills;
            best->cache->urgentPoll.store(false);
            cursor = nextCursor;
        }
        return best;
    }
    bool volumePlaying(const PreparedPCMCache &paused) const {
        const auto volume = paused.reader->externalVolume;
        return std::any_of(entries.begin(), entries.end(), [&](const auto &entry) {
            const auto cache = entry->cache.lock();
            return cache && cache->active.load() && cache->reader->external &&
                cache->reader->externalVolume == volume;
        });
    }
    void run() {
        std::unique_lock<std::mutex> lock(mutex);
        while (!closing) {
            const auto now = Clock::now();
            auto job = nextJob(now);
            if (!job) {
                auto deadline = Clock::time_point::max();
                for (const auto &entry : entries) {
                    if (entry->claimed) continue;
                    const auto cache = entry->cache.lock();
                    if (cache && (cache->active.load() || (!PreparedAudioMemory::startupPending() && cache->needsPreroll()) ||
                                  cache->releaseRequested.load() || cache->needsPauseWarmth() || cache->needsSeekIndex()))
                        deadline = std::min(deadline, entry->nextPoll);
                }
                if (deadline == Clock::time_point::max()) wake.wait(lock);
                else wake.wait_until(lock, std::max(deadline, now + std::chrono::milliseconds(1)));
                continue;
            }
            const bool probe = (job->kind == Work::keepWarm || job->kind == Work::seekIndex) &&
                job->cache->reader->external && !volumePlaying(*job->cache);
            lock.unlock();
            auto delay = std::chrono::milliseconds(8);
            @autoreleasepool {
                switch (job->kind) {
                case Work::release:
                    job->cache->collectIdlePages();
                    break;
                case Work::keepWarm:
                    if (probe && job->cache->generation.load() == job->generation && job->cache->needsPauseWarmth())
                        job->cache->reader->keepVolumeWarm();
                    delay = catlive::audio::mediaKeepWarmInterval;
                    break;
                case Work::seekIndex:
#if TARGET_OS_OSX
                    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
#endif
                    if (probe && job->cache->generation.load() == job->generation && job->cache->needsPauseWarmth())
                        job->cache->reader->keepVolumeWarm();
                    job->cache->reader->extendSeekIndex([&] {
                        return job->cache->generation.load() != job->generation || !job->cache->needsSeekIndex();
                    });
#if TARGET_OS_OSX
                    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
#endif
                    delay = std::chrono::milliseconds(16);
                    break;
                case Work::criticalRefill:
                case Work::urgentRefill:
                case Work::refill:
                case Work::preroll:
                    const auto result = job->cache->prefetch(0, nullptr, true, false, job->generation,
                                                             job->refillsActiveSource());
                    if (result == PreparedPCMCache::Prefetch::pending) delay = std::chrono::milliseconds(0);
                    if (result == PreparedPCMCache::Prefetch::busy) delay = std::chrono::milliseconds(2);
                    break;
                }
            }
            lock.lock();
            if (job->refillsActiveSource()) --activeRefills;
            job->entry->nextPoll = Clock::now() + delay;
            job->entry->claimed = false;
        }
    }
    PreparedPCMWorkers() {
        // Register the cache singleton's destructor first: decoder threads
        // must be joined before their global recent-block mutex is destroyed.
        (void)PreparedPCMReader::recentBlocks();
        // A blocked file decoder must not prevent healthy stems from refilling.
        // The per-cache try-lock serializes each decoder without blocking the
        // other worker; neither worker runs on the audio callback.
        for (auto &thread : threads) thread = std::thread([this] {
#if TARGET_OS_OSX
            // Source reads are on the Play/Seek path. Keep them above
            // maintenance work and below the dedicated graph-render worker.
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
#endif
            run();
        });
    }
public:
    static PreparedPCMWorkers &shared() { static PreparedPCMWorkers workers; return workers; }
    void add(const std::shared_ptr<PreparedPCMCache> &cache) {
        std::lock_guard<std::mutex> lock(mutex);
        entries.push_back(std::make_shared<Entry>(cache));
    }
    // Control/preparation threads only; the audio callback never signals locks.
    void requestWake(PreparedPCMCache &cache) {
        std::lock_guard<std::mutex> lock(mutex);
        cache.urgentPoll.store(true);
        wake.notify_one();
    }
    void generationChanged() {
        std::lock_guard<std::mutex> lock(mutex);
        wake.notify_all();
    }
    ~PreparedPCMWorkers() { { std::lock_guard<std::mutex> lock(mutex); closing = true; } wake.notify_all(); for (auto &thread : threads) thread.join(); }
};

void notifyPreparedMediaWorkers() {
    PreparedPCMWorkers::shared().generationChanged();
}

#include "JarasSharedStretch.inc"

struct PreparedClipKernel : PreparedRenderSource {
    const bool diagnosticsEnabled = [] { const char *value = getenv("CATLIVE_BUFFERED_MAC_AUDIO_DIAGNOSTICS"); return value && strcmp(value, "1") == 0; }();
    std::atomic<uint64_t> diagnosticRuns{0}, diagnosticHits{0}, diagnosticHistory{0};
    std::atomic<double> diagnosticAhead{0}, diagnosticRate{1};
    std::atomic<int> diagnosticFirstFrames{0};
    const double sampleRate;
    const int channels;
    const uint64_t timingID = [] { static std::atomic<uint64_t> next{0}; return ++next; }();
    std::shared_ptr<PreparedTimingState> timing;
    std::atomic<uint64_t> timingRun{0};
    std::shared_ptr<PreparedPCMCache> cache;
    std::mutex preparation;
    std::shared_ptr<PreparedStretchGroup> stretchGroup;
    PreparedStretchGroup::Pool::Lease stretch;
    PreparedStretchGroup::Pool::Lease pendingStretch;
    PreparedStretchKey parallelKey;
    // 0: idle, 1: queued, 2: running, 3: completed. The graph can claim its
    // source before a helper does, while helpers prepare the remaining tracks.
    std::atomic<unsigned> parallelJob{0};
    bool parallelInPlaceReady = false, parallelInPlaceOK = true;
    int parallelConsumed = 0;
    int pendingConsumed = 0;
    int seekFrames = 0;
    std::array<std::vector<float>, 2> input, output;
    catlive::audio::RealtimeRunState playback;
    std::atomic<uint64_t> startHost{0}, misses{0};
    std::atomic<double> rate{1}, semitones{0}, endFrame{0}, position{0};
    double source = 0, ahead = 0, preparedFrame = -1, preparedRate = 1, preparedPitch = 0;
    double dryClockFrame = 0;
    uint64_t dryClockHost = 0;
    double dryNextSample = std::numeric_limits<double>::quiet_NaN();
    // Control-side only, protected by preparation. A cache URL/range alone is
    // not evidence that its PCM and spectral history were successfully primed.
    bool prepared = false;
    bool registeredActive = false; // Control side, after playback quiescence.
    std::atomic<bool> streamingSuspended{false};
    bool spectral = false, ramp = false, progressiveRamp = false;
    bool firstPagePrepared = false;
    bool nativeTempo = true;
    bool mobileClockAnchored = false;
    double mobileClockOffset = 0;
    int rampFrame = 0;
    PreparedClipKernel(double sr, int ch) : sampleRate(sr), channels(ch) {
        for (auto &buffer : output) buffer.resize(PreparedStretchState::maximumFrames);
    }
    void stopRegisteredPlayback() {
        playback.stop(); playback.waitStopped();
        if (registeredActive) { stretchGroup->deactivate(); registeredActive = false; }
    }
    ~PreparedClipKernel() {
        stopRegisteredPlayback();
        if (timing) timing->remove(timingID);
        releaseStretchGroup();
    }

    // A pooled voice can move to another file while other voices keep the
    // previous group alive. Its reservation must follow its current reader.
    void releaseStretchGroup() {
        if (!stretchGroup) return;
        pendingStretch.reset(); pendingConsumed = 0;
        stretch.reset();
        {
            std::lock_guard<std::mutex> lock(stretchGroup->preparation);
            assert(!registeredActive && stretchGroup->registeredVoices > 0);
            --stretchGroup->registeredVoices;
        }
        stretchGroup.reset();
    }
    void configureStretchGroup(bool deferInactive = false) {
        if (stretchGroup && stretchGroup->reader == cache->reader) {
            if (!stretch) {
                std::lock_guard<std::mutex> lock(stretchGroup->preparation);
                const auto count = stretchGroup->registeredVoices;
                if (!stretchGroup->reserveStates(count <= 2 ? count : count * 2 - 1, sampleRate)) return;
                stretch = stretchGroup->pool.acquire();
            }
            return;
        }
        releaseStretchGroup();
        stretchGroup = PreparedStretchGroup::open(cache->reader, sampleRate, deferInactive);
        if (!stretchGroup) return;
        stretch = stretchGroup->pool.acquire();
        if (!stretch) return;
        seekFrames = stretch->pitch.outputSeekLength(1.f);
        for (auto &buffer : input) buffer.resize(std::max(8192, seekFrames));
    }
    bool read(double first, double step, int frames, float *left, float *right) {
        if (!cache) return false;
        auto lease = cache->pages.read();
        std::array<const PreparedPCMPage*, PreparedPCMCache::pageCount> leases{};
        bool ok = true;
        auto value = [&](int64_t frame, int channel) -> float {
            if (frame < 0 || frame >= cache->length) return 0;
            const int64_t pageFirst = frame / PreparedPCMCache::pageSize * PreparedPCMCache::pageSize;
            const int slot = int(frame / PreparedPCMCache::pageSize % PreparedPCMCache::pageCount);
            auto &page = leases[slot];
            if (!page || page->first != pageFirst) page = cache->pageAt(pageFirst, lease);
            if (!page || page->first != pageFirst) { ok = false; return 0; }
            const auto index = frame - pageFirst;
            return index < page->count ? page->samples[channel][size_t(index)] : 0;
        };
        const double end = endFrame.load();
        const double loopFirst = cache->loopStart.load(), loopEnd = cache->loopEnd.load();
        const double wrappedFirst = cache->wrapped(first);
        // Non-looping PCM can end anywhere inside a render quantum. Limit
        // the copy to the valid prefix so simultaneous stem endings do not
        // switch whole blocks to the per-sample interpolation path.
        const int requestedFrames = frames;
        if (step == 1 && loopEnd <= loopFirst && first >= 0 && std::floor(first) == first) {
            const double remaining = std::min(double(cache->length), end) - first;
            frames = int(std::clamp(std::ceil(remaining), 0., double(frames)));
            if (frames < requestedFrames) {
                std::fill_n(left + frames, requestedFrames - frames, 0.f);
                std::fill_n(right + frames, requestedFrames - frames, 0.f);
            }
            if (frames == 0) return true;
        }
        // Normal-speed reads between loop/file boundaries need exact PCM,
        // not interpolation or atomic loop queries for every sample. Both the
        // dry signal and its warm spectral history use this bounded copy path.
        if (step == 1 && wrappedFirst >= 0 && std::floor(wrappedFirst) == wrappedFirst &&
            first + frames - 1 < end && wrappedFirst + frames <= cache->length &&
            (loopEnd <= loopFirst || wrappedFirst + frames <= loopEnd)) {
            int copied = 0;
            while (copied < frames) {
                const auto frame = int64_t(wrappedFirst) + copied;
                const auto pageFirst = frame / PreparedPCMCache::pageSize * PreparedPCMCache::pageSize;
                const auto *page = cache->pageAt(pageFirst, lease);
                const int offset = int(frame - pageFirst);
                const int count = std::min(frames - copied, PreparedPCMCache::pageSize - offset);
                const int available = page ? std::clamp(page->count - offset, 0, count) : 0;
                if (available > 0) {
                    std::copy_n(page->samples[0] + offset, available, left + copied);
                    std::copy_n(page->samples[1] + offset, available, right + copied);
                }
                if (available < count) {
                    std::fill_n(left + copied + available, count - available, 0.f);
                    std::fill_n(right + copied + available, count - available, 0.f);
                    if (!page) ok = false;
                }
                copied += count;
            }
            return ok;
        }
        // A changed BPM usually still reads entirely inside one decoded page.
        // Resolve that page once instead of querying wrap/page ownership four
        // times per stereo sample. Keep the same double-precision source clock
        // and linear interpolation as the boundary-aware path below.
        const double last = wrappedFirst + std::max(0, frames - 1) * step;
        if (frames > 0 && step > 0 && wrappedFirst >= 0 &&
            first + (frames - 1) * step < end && last + 1 < cache->length &&
            (loopEnd <= loopFirst || (wrappedFirst >= loopFirst && last + 1 < loopEnd))) {
            const int64_t pageFirst = int64_t(wrappedFirst) / PreparedPCMCache::pageSize * PreparedPCMCache::pageSize;
            const auto *page = cache->pageAt(pageFirst, lease);
            if (page && last + 1 < pageFirst + page->count) {
                for (int n = 0; n < frames; ++n) {
                    const double frame = wrappedFirst + n * step;
                    const int64_t index = int64_t(frame);
                    const float fraction = float(frame - index);
                    const auto offset = index - pageFirst;
                    const float l = page->samples[0][offset], r = page->samples[1][offset];
                    left[n] = fraction == 0 ? l : l + fraction * (page->samples[0][offset + 1] - l);
                    right[n] = fraction == 0 ? r : r + fraction * (page->samples[1][offset + 1] - r);
                }
                return true;
            }
        }
        for (int n = 0; n < frames; ++n) {
            const double unwrapped = first + n * step;
            if (unwrapped >= end) { left[n] = right[n] = 0; continue; }
            const double frame = cache->wrapped(unwrapped);
            const int64_t index = int64_t(std::floor(frame));
            const float fraction = float(frame - index);
            const int64_t next = int64_t(cache->wrapped(double(index + 1)));
            const float l = value(index, 0), r = value(index, 1);
            left[n] = fraction == 0 ? l : l + fraction * (value(next, 0) - l);
            right[n] = fraction == 0 ? r : r + fraction * (value(next, 1) - r);
        }
        return ok;
    }
    double framesForStartup(double speed, double tuning, double initialSeconds) const {
        const bool varispeed = speed != 1 && std::abs(tuning - 12 * std::log2(speed)) < 1e-8;
        const auto history = stretch->pitch.outputSeekLength(varispeed ? 1 : speed);
        return sampleRate * initialSeconds * speed + history * (varispeed ? speed : 1);
    }
    double prerollFrames(double speed) const {
        return (sampleRate * catlive::audio::mediaPrerollSeconds + seekFrames) * speed;
    }
    int prefetchPages(double speed) const {
        // Reserve at least two seconds on the output clock plus spectral
        // history. One extra refill interval amortizes random device latency.
        const auto frames = prerollFrames(speed) + sampleRate * speed;
        return std::clamp(int(std::ceil(frames / PreparedPCMCache::pageSize)) + 1,
                          2, PreparedPCMCache::pageCount);
    }
    double refillWatermark(double speed) const { return prerollFrames(speed); }
    bool prime(double frame, double speed, double tuning, bool firstPage = false) {
        parallelInPlaceReady = false; parallelConsumed = 0;
        pendingStretch.reset(); pendingConsumed = 0;
        source = ahead = frame;
        spectral = std::abs(tuning - 12 * std::log2(speed)) >= 1e-8;
        // Feed tempo directly to the stretcher instead of resampling every
        // sample and undoing that pitch change with spectral frequency mapping.
        // Keep exact varispeed playback on its existing neutral/resampling path.
        // This choice belongs to the scheduled run and its shared DSP history.
        nativeTempo = !(speed != 1 && !spectral);
        seekFrames = stretch->pitch.outputSeekLength(nativeTempo ? speed : 1);
        for (auto &buffer : input) if (buffer.size() < size_t(seekFrames)) buffer.resize(seekFrames);
        const PreparedStretchKey key{frame, speed, tuning, endFrame.load(), cache->loopStart.load(),
                                     cache->loopEnd.load(), seekFrames, spectral, frame, nativeTempo};
        std::lock_guard<std::mutex> lock(stretchGroup->preparation);
        auto seeded = stretchGroup->seed(key);
        if (seeded) {
            stretch = std::move(seeded);
        } else {
            if (!stretchGroup->pool.makeExclusive(stretch)) stretch = stretchGroup->pool.acquire();
            if (!stretch) return false;
            auto &pitch = stretch->pitch;
            pitch.setNeutralWarmup(!spectral);
            pitch.reset();
            pitch.setTransposeSemitones(float(nativeTempo ? tuning : tuning - 12 * std::log2(speed)));
            const bool complete = read(nativeTempo ? std::floor(frame) : frame, nativeTempo ? 1 : speed,
                                       seekFrames, input[0].data(), input[1].data());
            if (!complete && !firstPage) return false;
            const float *pointers[]{input[0].data(), input[1].data()};
            pitch.outputSeek(pointers, seekFrames);
            stretch->key = key;
            if (complete) stretchGroup->rememberSeed(stretch);
        }
        ahead += seekFrames * (nativeTempo ? 1 : speed);
        preparedFrame = frame; preparedRate = speed; preparedPitch = tuning;
        position.store(frame); rampFrame = 0;
        return true;
    }
    bool fillStretch(PreparedStretchState &state, const PreparedStretchKey &key) {
        auto &pitch = state.pitch;
        pitch.setTransposeSemitones(float(key.nativeTempo ? key.tuning : key.tuning - 12 * std::log2(key.speed)));
        pitch.setNeutralWarmup(!key.spectral);
        bool ok = true;
        bool historyComplete = true;
        double readFrame = key.frame;
        // A hard cut from nonzero PCM clicks even when the output buffer is
        // full. Ramp the final two milliseconds on the actual source clock,
        // after stretching. The end is shared by contiguous tempo fragments.
        const double releaseFrames = std::ceil(sampleRate * 0.002) * key.speed;
        for (int done = 0; done < key.count;) {
            const int capacity = key.nativeTempo
                ? int(input[0].size() / std::max(1., key.speed)) - 1 : 512;
            const int chunk = std::min({4096, key.count - done, capacity});
            const double inputFirst = key.nativeTempo ? std::floor(readFrame) : readFrame;
            const double inputEnd = std::floor(readFrame + chunk * key.speed);
            const int inputCount = key.nativeTempo ? int(inputEnd - inputFirst) : chunk;
            const bool historyReady = read(inputFirst, key.nativeTempo ? 1 : key.speed, inputCount, input[0].data(), input[1].data());
            historyComplete = historyComplete && historyReady;
            if (key.spectral || !firstPagePrepared) ok = historyReady && ok;
            const float *inputs[]{input[0].data(), input[1].data()};
            float *outputs[]{state.output[0].data() + done, state.output[1].data() + done};
            // The absolute input clock keeps converter prefix/suffix pulls
            // identical to an unsplit render, even at fractional tempo ratios.
            pitch.process(inputs, inputCount, outputs, chunk, key.nativeTempo ? key.speed : 0, readFrame);
            if (!key.spectral) ok = read(key.source + done * key.speed, key.speed, chunk, outputs[0], outputs[1]) && ok;
            if (key.source + (done + chunk - 1) * key.speed > key.end - releaseFrames) {
                for (int n = 0; n < chunk; ++n) {
                    const double remaining = key.end - (key.source + (done + n) * key.speed);
                    const float gain = float(std::clamp(remaining / releaseFrames, 0., 1.));
                    outputs[0][n] *= gain;
                    outputs[1][n] *= gain;
                }
            }
            readFrame += chunk * key.speed;
            done += chunk;
        }
        state.key = key; state.complete = ok && historyComplete;
        state.owner = timingID; state.run = timingRun.load();
        return ok;
    }
    bool sameStretchControls(const PreparedStretchState &state, double speed, double tuning) const {
        if (state.key.speed == speed && state.key.tuning == tuning) return true;
        // A converter may still need the suffix already rendered for another
        // copy. A project-wide tempo edit applies after that common PCM, rather
        // than forking a new history at every converter's rounding boundary.
        // An individual rate/pitch edit must still branch independently.
        double ownerRate = state.key.speed, ownerPitch = state.key.tuning;
        return timing && timing->read(state.owner, state.run, ownerRate, ownerPitch) &&
            ownerRate == speed && ownerPitch == tuning;
    }
    bool matchesStretch(const PreparedStretchState &state, double speed, double tuning, int consumed) const {
        const auto &key = state.key;
        return state.complete && key.frame + consumed * key.speed == ahead &&
            key.source + consumed * key.speed == source && key.end == endFrame.load() &&
            key.nativeTempo == nativeTempo &&
            key.loopStart == cache->loopStart.load() && key.loopEnd == cache->loopEnd.load() &&
            sameStretchControls(state, speed, tuning);
    }
    bool forkConsumedStretch(bool &ok) {
        // Keep the ancestor until every cached sample has been consumed. A
        // private edit in a partially consumed block resumes its exact prefix,
        // without adopting the other copy's unplayed rate/pitch or PCM.
        auto fork = stretchGroup->pool.acquire();
        assert(fork);
        if (!fork) return false;
        fork->copyStateFrom(*stretch);
        auto prefix = pendingStretch->key;
        prefix.count = pendingConsumed;
        if (prefix.count) ok = fillStretch(*fork, prefix) && ok;
        stretch = std::move(fork);
        pendingStretch.reset(); pendingConsumed = 0;
        return true;
    }
    bool processStretch(double speed, double tuning, int count) {
        bool ok = true;
        for (int done = 0; done < count;) {
            if (parallelInPlaceReady) {
                const auto &key = stretch->key;
                const int available = std::min(count - done, key.count - parallelConsumed);
                for (int ch = 0; ch < 2; ++ch)
                    std::copy_n(stretch->output[ch].data() + parallelConsumed, available, output[ch].data() + done);
                parallelConsumed += available; done += available;
                ahead = key.frame + parallelConsumed * key.speed;
                source = key.source + parallelConsumed * key.speed;
                ok = parallelInPlaceOK && ok;
                if (parallelConsumed == key.count) { parallelInPlaceReady = false; parallelConsumed = 0; }
                continue;
            }
            if (pendingStretch && !matchesStretch(*pendingStretch, speed, tuning, pendingConsumed)) {
                if (!forkConsumedStretch(ok)) return false;
            }
            if (!pendingStretch) {
                auto cached = stretch.cachedSuccessor();
                if (cached && matchesStretch(*cached, speed, tuning, 0)) {
                    if (diagnosticsEnabled) ++diagnosticHits;
                    pendingStretch = std::move(cached); pendingConsumed = 0;
                } else {
                    cached.reset();
                    if (diagnosticsEnabled) ++diagnosticRuns;
                    const PreparedStretchKey key{ahead, speed, tuning, endFrame.load(), cache->loopStart.load(),
                        cache->loopEnd.load(), count - done, spectral, source, nativeTempo};
                    if (stretchGroup->pool.makeExclusive(stretch)) {
                        ok = fillStretch(*stretch, key) && ok;
                        for (int ch = 0; ch < 2; ++ch)
                            std::copy_n(stretch->output[ch].data(), key.count, output[ch].data() + done);
                        ahead = key.frame + key.count * key.speed;
                        source = key.source + key.count * key.speed;
                        done += key.count;
                        continue;
                    }
                    auto fork = stretchGroup->pool.acquire();
                    assert(fork);
                    if (!fork) return false;
                    fork->copyStateFrom(*stretch);
                    ok = fillStretch(*fork, key) && ok;
                    if (fork->complete) stretch.publishSuccessor(fork);
                    pendingStretch = std::move(fork); pendingConsumed = 0;
                }
            }
            const auto &key = pendingStretch->key;
            const int available = std::min(count - done, key.count - pendingConsumed);
            for (int ch = 0; ch < 2; ++ch)
                std::copy_n(pendingStretch->output[ch].data() + pendingConsumed, available, output[ch].data() + done);
            pendingConsumed += available; done += available;
            ahead = key.frame + pendingConsumed * key.speed;
            source = key.source + pendingConsumed * key.speed;
            if (pendingConsumed == key.count) {
                stretch = std::move(pendingStretch); pendingConsumed = 0;
            }
        }
        return ok;
    }
    bool prepareParallel(unsigned frames, double graphRate, uint64_t host) override {
        if (!playback.enter()) return false;
        bool accepted = false;
        struct Exit { PreparedClipKernel &kernel; bool &accepted;
            ~Exit() { if (!accepted) kernel.playback.leave(); } } exit{*this, accepted};
        if (parallelInPlaceReady) return false;
        if (!cache || !stretch || source >= endFrame.load() || source == preparedFrame) return false;
        if (firstPagePrepared && !cache->fullReserveReady.load(std::memory_order_acquire)) return false;
        if (startHost.load() > host) return false;
        // A sample-rate converter may split a pull at a fractional boundary.
        // Keep that source on the serial path: an independently prepared
        // prefix can change the warm-to-spectral transition's history.
        if (sampleRate != graphRate) return false;
        if (!spectral && dryClockHost && std::isfinite(dryNextSample) &&
            std::abs(jaras::realtimeClock.sample - dryNextSample) > 1.5) return false;
        double speed = rate.load(), tuning = semitones.load();
        if (timing) timing->read(timingID, timingRun.load(), speed, tuning);
        const bool processing = spectral || std::abs(tuning - 12 * std::log2(speed)) >= 1e-8;
        // Neutral playback still advances the warm history for later edits.
        // Independent dry sources can prepare that work on the same helpers;
        // their returned PCM remains the unprocessed disk samples.
        // Only compute the guaranteed prefix. A converter may ask for one
        // extra frame; serial rendering finishes that tail at the current
        // controls instead of carrying old tempo PCM into the next graph pull.
        int count = std::clamp(int(std::floor(frames * sampleRate / graphRate)), 1,
                                     PreparedStretchState::maximumFrames);
        // Shared copies already reuse their common DSP on the serial path.
        // Only advance histories exclusively owned by this source. This avoids
        // copying large FFT state and cannot consume another copy's prefix.
        if (pendingStretch || stretch.cachedSuccessor() || !stretchGroup->pool.makeExclusive(stretch)) return false;
        parallelKey = {ahead, speed, tuning, endFrame.load(), cache->loopStart.load(),
                       cache->loopEnd.load(), count, processing, source, nativeTempo};
        parallelJob.store(1, std::memory_order_release);
        accepted = true;
        return true;
    }
    void executeParallel() override {
        unsigned expected = 1;
        if (!parallelJob.compare_exchange_strong(expected, 2, std::memory_order_acq_rel)) return;
        parallelInPlaceOK = fillStretch(*stretch, parallelKey);
        parallelConsumed = 0; parallelInPlaceReady = true;
        playback.leave();
        parallelJob.store(3, std::memory_order_release);
    }
    void finishParallel() override {
        const auto previous = parallelJob.exchange(0, std::memory_order_acq_rel);
        if (previous == 1) playback.leave();
        assert(previous != 2);
    }
    OSStatus render(const AudioTimeStamp *time, AVAudioFrameCount frames, AudioBufferList *buffers) {
        jaras::ScopedAudioDenormals denormals;
        if (parallelJob.load(std::memory_order_acquire)) {
            executeParallel();
            while (parallelJob.load(std::memory_order_acquire) == 2) std::this_thread::yield();
            parallelJob.store(0, std::memory_order_release);
        }
        for (UInt32 ch = 0; ch < buffers->mNumberBuffers; ++ch)
            if (buffers->mBuffers[ch].mData) memset(buffers->mBuffers[ch].mData, 0, buffers->mBuffers[ch].mDataByteSize);
        if (!playback.enter()) return noErr;
        struct Exit { catlive::audio::RealtimeRunState& state; ~Exit(){state.leave();} } exit{playback};
        if (!cache) return noErr;
        // RemoteIO drives the iPad graph in manual realtime mode. Its nodes
        // only carry sample timestamps; use the physical callback's common
        // clock rather than starting each source on its first render pull.
        auto sourceTime = *time;
        if (jaras::realtimeClock.host && jaras::realtimeClock.rate > 0 &&
            (time->mFlags & kAudioTimeStampSampleTimeValid)) {
            // A rate converter owns a local sample epoch. After it has been
            // gated or reset, dividing that counter by its rate does not give
            // the device timeline. Anchor each scheduled run to the physical
            // callback during preroll (the converter can reset while other
            // sources are connected), then retain sample-accurate progression
            // once PCM starts, including converter lookahead.
            if (!mobileClockAnchored || source == preparedFrame) {
                mobileClockOffset = jaras::realtimeClock.sample / jaras::realtimeClock.rate - time->mSampleTime / sampleRate;
                mobileClockAnchored = true;
            }
            sourceTime.mSampleTime += mobileClockOffset * sampleRate;
        }
        const auto physicalTime = jaras::physicalRenderTime(sourceTime, sampleRate);
        time = &physicalTime;
        const uint64_t start = startHost.load();
        int offset = 0;
        if (time->mFlags & kAudioTimeStampHostTimeValid) {
            if (start > time->mHostTime) {
                const double wait = jaras::hostSeconds(start - time->mHostTime) * sampleRate;
                if (wait >= frames) return noErr;
                offset = int(std::ceil(wait));
            }
        }
        double speed = rate.load(), tuning = semitones.load();
        if (timing) timing->read(timingID, timingRun.load(), speed, tuning);
        if (speed != preparedRate || tuning != preparedPitch) {
            const double shift = tuning - 12 * std::log2(speed);
            // Like Windows adoptTiming, retain the already-read input cursor.
            // Rescaling this lookahead would reread/skip PCM on every BPM edit.

            spectral = spectral || std::abs(shift) >= 1e-8;
            preparedRate = speed; preparedPitch = tuning;
            cache->lookaheadPages.store(prefetchPages(speed));
            cache->minimumAheadFrames.store(refillWatermark(speed));
            if (time->mFlags & kAudioTimeStampHostTimeValid) {
                dryClockHost = time->mHostTime + jaras::hostTicks(double(offset) / sampleRate);
                dryClockFrame = source;
                dryNextSample = std::numeric_limits<double>::quiet_NaN();
            }
        }
        if (!spectral && dryClockHost && (time->mFlags & kAudioTimeStampHostTimeValid)) {
            // A live graph edit can miss a render pull for only some tracks.
            // Dry copies must remain on the common host timeline rather than
            // permanently lagging by those missing buffers. No decoding or
            // spectral reset runs here; the prepared lookahead covers the jump.
            const double elapsed = time->mHostTime >= dryClockHost
                ? jaras::hostSeconds(time->mHostTime - dryClockHost)
                : -jaras::hostSeconds(dryClockHost - time->mHostTime);
            // Once started, the device's sample counter is authoritative.
            // HAL host timestamps can jitter by a few samples even during
            // perfectly continuous rendering; chasing that jitter would add
            // discontinuities. Host time is needed only for onset/epoch reset.
            const bool sampleValid = time->mFlags & kAudioTimeStampSampleTimeValid;
            const bool sampleEpoch = sampleValid && std::isfinite(dryNextSample);
            const double gap = sampleEpoch
                ? time->mSampleTime - dryNextSample : -1;
            const double expected = sampleEpoch && gap >= -1.5
                ? source + std::max(0., gap) * speed
                : dryClockFrame + (elapsed * sampleRate + offset) * speed;
            if (std::abs(expected - source) > 1.5 * speed) {
                const double aligned = speed == 1 ? std::round(expected) : expected;
                ahead += aligned - source;
                source = aligned;
            }
            if (sampleValid) dryNextSample = time->mSampleTime + frames;
        }
        unsigned missedBlocks = 0;
        for (int batchStart = offset; batchStart < int(frames);) {
            int batchCount = std::min(PreparedStretchState::maximumFrames, int(frames) - batchStart);
            if (firstPagePrepared && !spectral && speed == 1 &&
                !cache->fullReserveReady.load(std::memory_order_acquire)) {
                // A partial render can use the tail of the first page even
                // when its next page has not arrived.
                const auto at = cache->wrapped(source);
                const auto remaining = PreparedPCMCache::pageSize - std::fmod(at, double(PreparedPCMCache::pageSize));
                batchCount = std::min(batchCount, std::max(1, int(std::floor(remaining))));
            }
            if (diagnosticsEnabled && source == preparedFrame) diagnosticFirstFrames.store(batchCount);
            const bool processed = processStretch(speed, tuning, batchCount);
            if (!processed && progressiveRamp && !spectral) {
                // A dry stem can join a running transport after its PCM
                // arrives. Keep the shared clock running during a cache miss.
                ++missedBlocks;
                rampFrame = 0;
                batchStart += batchCount;
                continue;
            }
            for (int done = 0; done < batchCount;) {
                const int count = std::min(512, batchCount - done);
                bool ok = processed;
                if (!ok) ++missedBlocks;
                const int rampLength = progressiveRamp ? 64 : std::max(1, int(std::ceil(sampleRate * .003)));
                if (!ramp || rampFrame >= rampLength) {
                    for (int ch = 0; ch < channels && ch < int(buffers->mNumberBuffers); ++ch) {
                        auto *data = static_cast<float *>(buffers->mBuffers[ch].mData);
                        if (data) std::copy_n(output[std::min(ch, 1)].data() + done, count, data + batchStart + done);
                    }
                } else {
                    for (int n = 0; n < count; ++n) {
                        float gain = 1.f;
                        if (ramp && rampFrame < rampLength) gain *= float(rampFrame++) / float(std::max(1, rampLength - 1));
                        for (int ch = 0; ch < channels && ch < int(buffers->mNumberBuffers); ++ch) {
                            auto *data = static_cast<float *>(buffers->mBuffers[ch].mData);
                            if (data) data[batchStart + done + n] = output[std::min(ch, 1)][done + n] * gain;
                        }
                    }
                }
                done += count;
            }
            batchStart += batchCount;
        }
        if (missedBlocks) {
            misses.fetch_add(missedBlocks, std::memory_order_relaxed);
            PreparedAudioMemory::missedSourceBlocks.fetch_add(missedBlocks, std::memory_order_relaxed);
        }
        position.store(source);
        if (diagnosticsEnabled) {
            diagnosticHistory.store(stretch.handle(), std::memory_order_relaxed);
            diagnosticAhead.store(ahead, std::memory_order_relaxed);
            diagnosticRate.store(speed, std::memory_order_relaxed);
        }
        double wantedFrame = spectral ? std::max(ahead, source) : source;
        // A private edit can fork a partially consumed shared converter block.
        // Keep that block's input prefix until its history is fully adopted.
        if (pendingStretch) wantedFrame = std::min(wantedFrame, pendingStretch->key.frame);
        cache->requested.store(wantedFrame);
        return noErr;
    }
};
} // namespace

void JarasDeferWaveformSeekIndex(void) {
    static const auto quietTicks = [] {
        mach_timebase_info_data_t base; mach_timebase_info(&base);
        return uint64_t(350'000'000.0 * base.denom / base.numer);
    }();
    PreparedAudioMemory::seekIndexQuietUntil.store(mach_absolute_time() + quietTicks, std::memory_order_relaxed);
}
BOOL JarasWaveformSeekIndexShouldYield(void) {
    return PreparedAudioMemory::foregroundReadPending() ||
           mach_absolute_time() < PreparedAudioMemory::seekIndexQuietUntil.load(std::memory_order_relaxed);
}
void JarasBeginMediaStartup(void) {
    PreparedAudioMemory::foregroundReads.fetch_add(1, std::memory_order_acq_rel);
    PreparedAudioMemory::foregroundStarts.fetch_add(1, std::memory_order_acq_rel);
}
void JarasEndMediaStartup(void) {
    PreparedAudioMemory::foregroundStarts.fetch_sub(1, std::memory_order_acq_rel);
    PreparedAudioMemory::foregroundReads.fetch_sub(1, std::memory_order_acq_rel);
    notifyPreparedMediaWorkers();
}

@interface JarasPreparedMediaPreroll () {
@public
    PreparedPCMReader::Read _blocks;
    NSUInteger _byteCount;
}
@end

@implementation JarasPreparedMediaPreroll
- (NSUInteger)byteCount { return _byteCount; }
@end

@implementation JarasPreparedMediaReservation {
    std::shared_ptr<PreparedPCMReader> _reader;
}
+ (NSData *)buildSeekIndexForURL:(NSURL *)url frames:(int64_t)frames sampleRate:(double)sampleRate
                      cancelled:(BOOL (NS_NOESCAPE ^)(void))cancelled {
    const auto type = PreparedDiskInput::mediaType(url);
    if (!type || type == kAudioFileWAVEType || !url.fileSystemRepresentation ||
        frames <= 0 || !std::isfinite(sampleRate) || sampleRate < 1000 || sampleRate > 768000 || cancelled()) return nil;
    try {
        PreparedDiskInput input(url, type);
        const std::function<bool()> shouldStop = [&] { return cancelled(); };
        input.cancelled = &shouldStop;
        const auto opened = AudioFileOpenWithCallbacks(&input, PreparedDiskInput::read, nullptr, PreparedDiskInput::size,
                                                       nullptr, type, &input.audioFile);
        if (opened != noErr || shouldStop()) return nil;
        input.configureIndex(frames, sampleRate);
        input.cancelled = nullptr;
        while (input.indexPending.load() && !shouldStop()) input.indexStep(shouldStop);
        if (shouldStop() || input.nextIndexSample < frames || input.seekPoints.empty()) return nil;
        return [NSData dataWithBytes:input.seekPoints.data() length:input.seekPoints.size() * sizeof(PreparedDiskInput::SeekPoint)];
    } catch (...) { return nil; }
}
- (BOOL)onExternalVolume { return _reader && _reader->external; }
+ (instancetype)reserveFile:(AVAudioFile *)file peakCache:(NSURL *)peakCache {
    if (file.processingFormat.channelCount > 2) return nil;
    auto reader = PreparedPCMReader::open(file.url, peakCache, nullptr, file, false, true);
    if (!reader || !reader->diskInput) return nil;
    if (reader.use_count() == 1 && !reader->needsSeekIndex()) reader->releaseReadWindow();
    auto reservation = [self new];
    reservation->_reader = std::move(reader);
    return reservation;
}
- (JarasPreparedMediaPreroll *)preparePrerollFrom:(double)startTime
                                             to:(double)endTime
                                     byteBudget:(NSUInteger)byteBudget
                                      cancelled:(BOOL (NS_NOESCAPE ^)(void))cancelled {
    const auto rate = _reader->format.sampleRate;
    const auto start = startTime * rate, end = endTime * rate;
    if (!std::isfinite(start) || !std::isfinite(end) || start < 0 || start >= _reader->length || end <= start) return nil;
    constexpr int page = PreparedPCMReader::blockFrames;
    const auto pageBytes = page * _reader->format.channelCount * sizeof(float);
    if (pageBytes == 0 || byteBudget < pageBytes) return nil;
    const auto first = int64_t(start) / page * page;
    const auto last = std::min<int64_t>(_reader->length, int64_t(std::ceil(std::min(end, double(_reader->length)) / page)) * page);
    const auto limit = std::min<int64_t>(last, first + int64_t(byteBudget / pageBytes) * page);
    if (limit < last) return nil;
    const auto stop = [&] { return cancelled() || _reader->waitingReads.load(std::memory_order_relaxed) != 0 ||
                                   JarasWaveformSeekIndexShouldYield(); };
    auto preroll = [JarasPreparedMediaPreroll new];
    const auto batch = std::min(_reader->readBatchPages(), 4) * page;
    for (auto cursor = first; cursor < limit;) {
        if (stop()) return nil;
        bool busy = false;
        auto blocks = _reader->read(cursor, AVAudioFrameCount(std::min<int64_t>(batch, limit - cursor)),
                                    nullptr, true, busy, false, stop);
        if (blocks.empty()) return nil;
        cursor = blocks.back()->first + blocks.back()->count;
        for (auto &block : blocks) {
            preroll->_byteCount += block->ownedBytes;
            if (preroll->_byteCount > byteBudget) return nil;
            preroll->_blocks.push_back(std::move(block));
        }
    }
    return stop() ? nil : preroll;
}
- (BOOL)warmIndexStepUnlessCancelled:(BOOL (NS_NOESCAPE ^)(void))cancelled {
    if (!_reader->needsSeekIndex()) return YES;
    _reader->extendSeekIndex([&] { return cancelled(); });
    const bool complete = !_reader->needsSeekIndex();
    if (complete && _reader.use_count() == 1) _reader->releaseReadWindow();
    return complete;
}
@end

@implementation JarasPreparedClip {
    std::shared_ptr<PreparedClipKernel> _kernel;
    __weak JarasPreparedClipTiming *_timingOwner;
    AVAudioSourceNode *_node;
}
- (instancetype)initWithFormat:(AVAudioFormat *)format {
    return [self initWithFormat:format timing:nil];
}
- (instancetype)initWithFormat:(AVAudioFormat *)format timing:(JarasPreparedClipTiming *)timing {
    if ((self = [super init])) {
        _kernel = std::make_shared<PreparedClipKernel>(format.sampleRate, int(format.channelCount));
        if (timing) {
            _kernel->timing = [timing preparedTimingState];
            _timingOwner = timing;
            [timing addRenderSource:_kernel];
        }
        auto kernel = _kernel;
        _node = [[AVAudioSourceNode alloc] initWithFormat:format renderBlock:^OSStatus(BOOL *silent, const AudioTimeStamp *time, AVAudioFrameCount count, AudioBufferList *buffers) {
            *silent = !kernel->playback.running();
            return kernel->render(time, count, buffers);
        }];
    }
    return self;
}
- (AVAudioSourceNode *)node { return _node; }
+ (NSDictionary<NSString *, NSNumber *> *)memoryDiagnostics {
    return @{ @"pcmBytes":@(PreparedAudioMemory::pcmBytes.load(std::memory_order_relaxed)),
        @"pcmBlocks":@(PreparedAudioMemory::pcmBlocks.load(std::memory_order_relaxed)),
        @"readers":@(PreparedAudioMemory::readers.load(std::memory_order_relaxed)),
        @"decodedReads":@(PreparedAudioMemory::decodedReads.load(std::memory_order_relaxed)),
        @"missedSourceBlocks":@(PreparedAudioMemory::missedSourceBlocks.load(std::memory_order_relaxed)),
        @"packetWarmups":@(PreparedDiskInput::packetWarmups.load(std::memory_order_relaxed)),
        @"caches":@(PreparedAudioMemory::caches.load(std::memory_order_relaxed)),
        @"stretchStates":@(PreparedAudioMemory::stretchStates.load(std::memory_order_relaxed)),
        @"streamReads":@(catlive::audio::SequentialMediaFile::readCalls.load(std::memory_order_relaxed)),
        @"streamReadBytes":@(catlive::audio::SequentialMediaFile::readBytes.load(std::memory_order_relaxed)),
        @"largestStreamRead":@(catlive::audio::SequentialMediaFile::largestRead.load(std::memory_order_relaxed)),
        @"keepAliveReads":@(catlive::audio::SequentialMediaFile::keepAliveReads.load(std::memory_order_relaxed)),
        @"seekIndexPoints":@(PreparedDiskInput::indexPoints.load(std::memory_order_relaxed)),
        @"indexedSeeks":@(PreparedDiskInput::indexedSeeks.load(std::memory_order_relaxed)),
        @"mp3WindowSeeks":@(PreparedDiskInput::mp3WindowSeeks.load(std::memory_order_relaxed)),
        @"persistedSeekIndexes":@(PreparedDiskInput::persistedIndexLoads.load(std::memory_order_relaxed)) };
}
- (double)sourcePosition { return _kernel->position.load() / _kernel->sampleRate; }
- (BOOL)playing { return _kernel->playback.running(); }
- (uint64_t)underruns { return _kernel->misses.load(); }
- (NSDictionary<NSString *, NSNumber *> *)processingDiagnostics {
    if (!_kernel->diagnosticsEnabled) return @{};
    return @{@"runs":@(_kernel->diagnosticRuns.load()), @"hits":@(_kernel->diagnosticHits.load()),
        @"history":@(_kernel->diagnosticHistory.load()), @"ahead":@(_kernel->diagnosticAhead.load()),
        @"rate":@(_kernel->diagnosticRate.load()), @"onset":@(_kernel->startHost.load()),
        @"preparedFrame":@(_kernel->preparedFrame), @"end":@(_kernel->endFrame.load()),
        @"firstFrames":@(_kernel->diagnosticFirstFrames.load()),
        @"group":@(reinterpret_cast<uintptr_t>(_kernel->stretchGroup.get()))};
}
- (BOOL)prepareURL:(NSURL *)url sourceFrame:(double)frame endFrame:(double)end rate:(double)rate pitch:(double)pitch loopStart:(double)loopStart loopEnd:(double)loopEnd error:(NSError **)error {
    const auto generation = _kernel->timing ? _kernel->timing->seekGeneration.load(std::memory_order_acquire) : 0;
    return [self prepareURL:url sourceFrame:frame endFrame:end rate:rate pitch:pitch
                  loopStart:loopStart loopEnd:loopEnd generation:generation error:error];
}
- (BOOL)prepareURL:(NSURL *)url sourceFrame:(double)frame endFrame:(double)end rate:(double)rate pitch:(double)pitch loopStart:(double)loopStart loopEnd:(double)loopEnd generation:(uint64_t)generation error:(NSError **)error {
    return [self prepareURL:url sourceFrame:frame endFrame:end rate:rate pitch:pitch
                  loopStart:loopStart loopEnd:loopEnd generation:generation peakCache:nil error:error];
}
- (BOOL)prepareURL:(NSURL *)url sourceFrame:(double)frame endFrame:(double)end rate:(double)rate pitch:(double)pitch loopStart:(double)loopStart loopEnd:(double)loopEnd generation:(uint64_t)generation peakCache:(NSURL *)peakCache error:(NSError **)error {
    return [self prepareURL:url sourceFrame:frame endFrame:end rate:rate pitch:pitch loopStart:loopStart
                    loopEnd:loopEnd generation:generation peakCache:peakCache shortIdleStart:NO error:error];
}
- (BOOL)prepareURL:(NSURL *)url sourceFrame:(double)frame endFrame:(double)end rate:(double)rate pitch:(double)pitch loopStart:(double)loopStart loopEnd:(double)loopEnd generation:(uint64_t)generation peakCache:(NSURL *)peakCache shortIdleStart:(BOOL)shortIdleStart error:(NSError **)error {
    return [self prepareURL:url sourceFrame:frame endFrame:end rate:rate pitch:pitch loopStart:loopStart loopEnd:loopEnd
                 generation:generation peakCache:peakCache shortIdleStart:shortIdleStart firstPageStart:NO error:error];
}
- (BOOL)prepareURL:(NSURL *)url sourceFrame:(double)frame endFrame:(double)end rate:(double)rate pitch:(double)pitch loopStart:(double)loopStart loopEnd:(double)loopEnd generation:(uint64_t)generation peakCache:(NSURL *)peakCache shortIdleStart:(BOOL)shortIdleStart firstPageStart:(BOOL)firstPageStart error:(NSError **)error {
    return [self prepareURL:url sourceFrame:frame endFrame:end rate:rate pitch:pitch loopStart:loopStart loopEnd:loopEnd
                 generation:generation peakCache:peakCache shortIdleStart:shortIdleStart firstPageStart:firstPageStart mediaHeader:nil error:error];
}
- (BOOL)prepareURL:(NSURL *)url sourceFrame:(double)frame endFrame:(double)end rate:(double)rate pitch:(double)pitch loopStart:(double)loopStart loopEnd:(double)loopEnd generation:(uint64_t)generation peakCache:(NSURL *)peakCache shortIdleStart:(BOOL)shortIdleStart firstPageStart:(BOOL)firstPageStart mediaHeader:(AVAudioFile *)mediaHeader error:(NSError **)error {
    if (!std::isfinite(frame) || !std::isfinite(end) || !std::isfinite(rate) || !std::isfinite(pitch) ||
        !std::isfinite(loopStart) || !std::isfinite(loopEnd) || frame < 0 || end < frame || rate <= 0 || rate > 32) {
        if (error) *error = [NSError errorWithDomain:@"CatLive.PreparedAudio" code:2 userInfo:@{NSLocalizedDescriptionKey:@"Invalid source playback range or rate"}];
        return NO;
    }
    using Clock = std::chrono::steady_clock;
    const bool firstPage = firstPageStart && rate == 1 && pitch == 0;
    static const bool profile = getenv("CATLIVE_PROFILE_LAYOUT") && strcmp(getenv("CATLIVE_PROFILE_LAYOUT"), "1") == 0;
    const auto started = Clock::now();
    std::lock_guard<std::mutex> lock(_kernel->preparation);
    const auto cancelled = [&] {
        return _kernel->timing && generation != _kernel->timing->seekGeneration.load(std::memory_order_acquire);
    };
    const auto reportCancellation = [&]() -> BOOL {
        if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil];
        return NO;
    };
    if (cancelled()) return reportCancellation();
    _kernel->stopRegisteredPlayback();
    auto &cache = _kernel->cache;
    if (_kernel->prepared && cache && [cache->url isEqual:url] && _kernel->source == frame && _kernel->preparedFrame == frame &&
        _kernel->preparedRate == rate && _kernel->preparedPitch == pitch && _kernel->endFrame.load() == end &&
        cache->loopStart.load() == loopStart && cache->loopEnd.load() == loopEnd && (!_kernel->firstPagePrepared || firstPage)) {
        cache->active.store(false);
        cache->generation.store(generation);
        cache->allowIdleSeekIndex.store(!shortIdleStart);
        return _kernel->stretchGroup->prepareActivation(_kernel->sampleRate);
    }
    _kernel->prepared = false;
    _kernel->firstPagePrepared = firstPage;
    _kernel->streamingSuspended.store(false);
    ++_kernel->timingRun;
    if (cache) {
        cache->warming.store(false);
        cache->active.store(false);
    }
    if (!cache || ![cache->url isEqual:url]) {
        AVAudioFile *metadata = firstPage && [mediaHeader.url isEqual:url] ? mediaHeader : nil;
        auto reader = PreparedPCMReader::open(url, peakCache, error, metadata, true);
        if (cancelled()) return reportCancellation();
        if (!reader) return NO;
        cache = std::make_shared<PreparedPCMCache>(std::move(reader), _kernel->timing);
        PreparedPCMWorkers::shared().add(cache);
    }
    if (firstPage && !cancelled()) cache->reader->refreshSeekIndex(peakCache, cancelled);
    if (cancelled()) return reportCancellation();
    const auto opened = Clock::now();
    _kernel->configureStretchGroup(true);
    // Concurrent heads need an extra working history. Reserve it with the
    // decoder preparation, not while the UI commits hundreds of start calls.
    if (!_kernel->stretch || !_kernel->stretchGroup->prepareActivation(_kernel->sampleRate)) {
        if (error) *error = [NSError errorWithDomain:@"CatLive.PreparedAudio" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Could not reserve source processing"}];
        return NO;
    }
    {
        // Publish a coherent preparation only while the worker is excluded.
        // Leave it inactive if synchronous preparation or priming fails.
        std::lock_guard<std::mutex> decoderLock(cache->decoder);
        cache->releaseRequested.store(false);
        cache->generation.store(generation);
        cache->allowIdleSeekIndex.store(!shortIdleStart);
        cache->loopStart.store(loopStart); cache->loopEnd.store(loopEnd);
        cache->requested.store(frame);
        if (firstPage && cache->reader->external) cache->progressiveStartFrame = frame;
        else cache->progressiveStartFrame.reset();
        cache->bufferedThrough.store(frame, std::memory_order_relaxed);
        cache->fullReserveReady.store(false, std::memory_order_release);
        cache->lookaheadPages.store(_kernel->prefetchPages(rate));
        cache->minimumAheadFrames.store(_kernel->refillWatermark(rate));
    }
    _kernel->endFrame.store(end); _kernel->rate.store(rate); _kernel->semitones.store(pitch);
    const double pageOffset = std::fmod(cache->wrapped(frame), double(PreparedPCMCache::pageSize));
    const auto pageCount = [pageOffset](double frames) {
        return std::clamp(int(std::ceil((pageOffset + frames + 2) / PreparedPCMCache::pageSize)),
                          2, PreparedPCMCache::pageCount);
    };
    // A cached cue covers a range. Rebase its output and converter history
    // to the requested frame without replacing the full decoded reserve.
    const auto setup = Clock::now();
    const int progressivePages = cache->startupPages(pageOffset);
    const int cachedPages = firstPage ? progressivePages : pageCount(_kernel->framesForStartup(rate, pitch, 0.1));
    auto result = cache->prefetch(cachedPages, nullptr, false, true);
    if (result == PreparedPCMCache::Prefetch::busy) {
        // Keep a margin for a full round of independent WAV refills.
        const double initialSeconds = shortIdleStart ? 0.20 :
            cache->reader->isBufferedWAV() ? 1.0 : cache->reader->external ? 0.25 : 0.6;
        const int initialPages = firstPage ? progressivePages : pageCount(_kernel->framesForStartup(rate, pitch, initialSeconds));
        result = cache->prefetch(initialPages, error);
    }
    if (result == PreparedPCMCache::Prefetch::cancelled || cancelled()) return reportCancellation();
    if (result != PreparedPCMCache::Prefetch::ready) return NO;
    const auto primedPCM = Clock::now();
    if (!_kernel->prime(frame, rate, pitch, firstPage)) {
        if (error) *error = [NSError errorWithDomain:@"CatLive.PreparedAudio" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Could not prepare source audio"}];
        return NO;
    }
    if (cancelled()) return reportCancellation();
    _kernel->prepared = true;
    {
        std::lock_guard<std::mutex> decoderLock(cache->decoder);
        cache->prerollPages = pageCount(_kernel->prerollFrames(rate));
    }
    if (firstPage && profile) {
        const auto milliseconds = [](auto duration) { return std::chrono::duration<double, std::milli>(duration).count(); };
        NSLog(@"CATLIVE_FIRST_PCM_PAGE file=%@ frame=%.0f open=%.2fms setup=%.2fms pcm=%.2fms prime=%.2fms",
              url.lastPathComponent, frame, milliseconds(opened - started), milliseconds(setup - opened),
              milliseconds(primedPCM - setup), milliseconds(Clock::now() - primedPCM));
    }
    return YES;
}
- (void)prefillReserve {
    {
        std::lock_guard<std::mutex> lock(_kernel->preparation);
        if (!_kernel->prepared || !_kernel->cache || _kernel->cache->active.load() ||
            !_kernel->cache->generationCurrent()) return;
        _kernel->cache->warming.store(true);
        PreparedPCMWorkers::shared().requestWake(*_kernel->cache);
    }
}
- (void)startAtHostTime:(uint64_t)host ramp:(BOOL)ramp progressive:(BOOL)progressive {
    std::lock_guard<std::mutex> lock(_kernel->preparation);
    _kernel->stopRegisteredPlayback();
    if (!_kernel->prepared) return;
    if (!_kernel->stretchGroup->activate(_kernel->sampleRate)) return;
    _kernel->registeredActive = true;
    _kernel->ramp = ramp;
    // A prepared attack is already valid PCM. The 64-sample de-click only
    // follows a real missing block; the render path resets rampFrame there.
    _kernel->rampFrame = progressive ? 64 : 0;
    _kernel->progressiveRamp = progressive;
    _kernel->mobileClockAnchored = false;
    _kernel->startHost.store(host);
    _kernel->dryClockHost = host;
    _kernel->dryClockFrame = _kernel->source;
    _kernel->dryNextSample = std::numeric_limits<double>::quiet_NaN();
    if (_kernel->cache) {
        _kernel->cache->pauseUntil.store(0, std::memory_order_relaxed);
        _kernel->cache->active.store(true);
        _kernel->cache->allowIdleSeekIndex.store(true);
        _kernel->cache->warming.store(false);
        PreparedPCMWorkers::shared().requestWake(*_kernel->cache);
    }
    _kernel->playback.start();
}
- (void)startAtHostTime:(uint64_t)host ramp:(BOOL)ramp {
    [self startAtHostTime:host ramp:ramp progressive:NO];
}
- (void)startProgressivelyAtHostTime:(uint64_t)host {
    [self startAtHostTime:host ramp:YES progressive:YES];
}
- (void)setRate:(double)rate pitch:(double)pitch {
    if (!std::isfinite(rate) || rate <= 0 || rate > 32 || !std::isfinite(pitch)) return;
    if (_kernel->timing) _kernel->timing->set(_kernel->timingID, {_kernel->timingRun.load(), rate, pitch});
    else { _kernel->rate.store(rate); _kernel->semitones.store(pitch); }
}
- (void)setEndFrame:(double)end { _kernel->endFrame.store(end); }
- (void)stop {
    _kernel->playback.stop();
    if (_kernel->cache) _kernel->cache->markPaused();
}
- (void)suspendIdleStreaming {
    if (_kernel->streamingSuspended.load()) return;
    std::unique_lock<std::mutex> lock(_kernel->preparation, std::try_to_lock);
    if (!lock.owns_lock()) return;
    _kernel->playback.stop();
    // The UI must not spin until a render callback releases its PCM history.
    if (!_kernel->playback.stopped()) return;
    _kernel->stopRegisteredPlayback();
    _kernel->prepared = false;
    _kernel->streamingSuspended.store(true);
    // A stopped transition must not pin the active source's FFT history. Its
    // next prepare reacquires reserved storage on the control side. Otherwise
    // every independent stem copies a complete history on the first Play.
    _kernel->pendingStretch.reset(); _kernel->pendingConsumed = 0;
    _kernel->stretch.reset();
    _kernel->parallelInPlaceReady = false; _kernel->parallelConsumed = 0;
    if (auto group = _kernel->stretchGroup) {
        // The render lease is gone. Reclaim inactive FFT buffers off the
        // control thread; the group rechecks which slots are still unused.
        static dispatch_queue_t reclaim = dispatch_queue_create("com.catlive.idle-stretch", DISPATCH_QUEUE_SERIAL);
        dispatch_async(reclaim, ^{ group->trimStoppedTransitionStorage(); });
    }
    if (_kernel->cache) {
        _kernel->cache->releaseIdlePages();
        PreparedPCMWorkers::shared().requestWake(*_kernel->cache);
    }
}
- (void)dealloc { [self stop]; [_timingOwner removeRenderSource:_kernel.get()]; }
@end
#endif
