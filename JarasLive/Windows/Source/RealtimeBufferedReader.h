#pragma once
#include "../../Core/Audio/SequentialMediaFile.hpp"
#include "Common.h"
#include "AudioFormats.h"
namespace catlive {
// Decode on the existing read-ahead worker. Audio only leases immutable pages:
// no mutex, file I/O, allocation, deletion, notification or waiting at timeout 0.
class RealtimeBufferedReader final : public AudioFormatReader, private TimeSliceClient {
public:
    RealtimeBufferedReader(AudioFormatReader *reader, TimeSliceThread &worker, int capacity,
                           int64 startFrame = 0, int64 reservedThrough = 0,
                           std::atomic<unsigned>* urgentRefills = nullptr, bool waitForPlayback = false,
                           const AudioBuffer<float>* onset = nullptr, bool externalJump = false)
        : AudioFormatReader(nullptr, reader->getFormatName()), source(reader), thread(worker),
          pageCount(std::max(4, (capacity + pageFrames - 1) / pageFrames + 3)),
          pages(std::make_unique<Page[]>(size_t(pageCount))),
          reservedStart(std::max<int64>(0, startFrame)), reservedEnd(reservedThrough), requested(reservedStart),
          urgentRefills(urgentRefills), enabled(!waitForPlayback), onset(onset), externalJump(externalJump) {
        sampleRate=source->sampleRate;lengthInSamples=source->lengthInSamples;
        numChannels=source->numChannels;bitsPerSample=32;usesFloatingPointData=true;
        thread.addTimeSliceClient(this);
    }
    ~RealtimeBufferedReader() override {
        thread.removeTimeSliceClient(this);
        reportUrgency(false);
    }
    void notePlaybackDemand(int64 at) noexcept {
        lastPlayback.store(Time::getMillisecondCounter(), std::memory_order_relaxed);
        activate(at);
    }
    void activate(int64 at) noexcept {
        request(at);
        if (!enabled.load(std::memory_order_relaxed)) enabled.store(true, std::memory_order_release);
    }
    void park() noexcept { enabled.store(false, std::memory_order_release); }
    void setReadTimeout(int milliseconds)noexcept{timeout.store(std::max(0,milliseconds),std::memory_order_relaxed);}
    void request(int64 at) noexcept { requested.store(std::max<int64>(0, at), std::memory_order_relaxed); }
    bool readSamples(int *const *output,int channels,int offset,int64 at,int count)override {
        request(at);
        const int wait=timeout.load(std::memory_order_relaxed);
        if(wait==0) {
            const auto result=copyPages(output,channels,offset,at,count);
            return result.complete && result.decoded;
        }
        // Only offline export opts into waiting. Live and preparation probes use 0.
        const auto began=Time::getMillisecondCounter();
        do {
            const auto result=copyPages(output,channels,offset,at,count);
            if(result.complete)return result.decoded;
            if(uint32(Time::getMillisecondCounter()-began)>=uint32(wait))return false;
            Thread::sleep(1);
        }while(true);
    }
private:
    static constexpr int pageFrames=16384;
    // One writer bit and 31 reader-count bits. A rejected lease still owns its
    // count until release, including when decoding finishes in the meantime.
    static constexpr uint32 writing=uint32(1)<<31;
    static_assert(std::atomic<uint32>::is_always_lock_free && std::atomic<int64>::is_always_lock_free);
    struct Page {
        std::atomic<uint32> readers{0};
        std::atomic<int64> first{-1};
        AudioBuffer<float> pcm;
        bool decoded=false; // read/written only while the page is leased
        uint32 retryAt=0; // Producer only.
    };
    std::unique_ptr<AudioFormatReader> source;
    TimeSliceThread &thread;
    const int pageCount;
    std::unique_ptr<Page[]> pages;
    const int64 reservedStart, reservedEnd;
    std::atomic<int64> requested{0};
    std::atomic<int> timeout{0};
    std::atomic<unsigned>* const urgentRefills;
    std::atomic<bool> enabled;
    std::atomic<uint32> lastPlayback{0};
    const AudioBuffer<float>* const onset;
    const bool externalJump;
    bool reportedUrgent = false; // Fill worker only, until it is detached.

    void reportUrgency(bool urgent) noexcept {
        if (!urgentRefills || reportedUrgent == urgent) return;
        reportedUrgent = urgent;
        if (urgent) urgentRefills->fetch_add(1, std::memory_order_relaxed);
        else urgentRefills->fetch_sub(1, std::memory_order_relaxed);
    }
    int forwardPageLimit(int64 at) const noexcept {
        const int forwardPages = pageCount - 1;
        return externalJump && timeout.load(std::memory_order_relaxed) == 0 && at >= reservedStart
            ? audio::seekReadAheadPages(double(at - reservedStart), sampleRate, pageFrames, 2, forwardPages)
            : forwardPages;
    }
    void updateUrgency(int64 at, int64 forward) noexcept {
        if (!urgentRefills) return;
        const auto last = lastPlayback.load(std::memory_order_relaxed);
        if (last == 0 || uint32(Time::getMillisecondCounter() - last) > 100) {
            reportUrgency(false);
            return;
        }
        auto lowWater = int64(std::ceil(sampleRate * audio::mediaPrerollSeconds));
        if (externalJump)
            lowWater = std::min(lowWater, int64(forwardPageLimit(at) - 1) * pageFrames);
        const auto watermark = std::min(lengthInSamples, at + lowWater);
        auto next = forward;
        while (next < watermark) {
            const auto base = next / pageFrames * pageFrames;
            const auto& page = pages[size_t((base/pageFrames)%pageCount)];
            const auto first = page.first.load(std::memory_order_acquire);
            if (first < 0 || first > next || first < base || !page.decoded) break;
            next = base + pageFrames;
        }
        reportUrgency(next < watermark);
    }
    struct CopyResult { bool complete=true,decoded=true; };
    CopyResult copyPages(int *const *output,int channels,int offset,int64 at,int count)noexcept {
        CopyResult result;
        for(int done=0;done<count;) {
            const auto position=at+done;
            if (onset && position >= reservedStart && position < reservedEnd) {
                const int prefix = int(std::min<int64>(count - done, reservedEnd - position));
                const int first = int(position - reservedStart);
                for (int ch = 0; output && ch < channels; ++ch) if (output[ch]) {
                    auto *destination = reinterpret_cast<float*>(output[ch]) + offset + done;
                    if (ch < onset->getNumChannels())
                        FloatVectorOperations::copy(destination, onset->getReadPointer(ch, first), prefix);
                    else FloatVectorOperations::clear(destination, prefix);
                }
                done += prefix;
                continue;
            }
            int chunk=position<0?int(std::min<int64>(count-done,-position)):
                position>=lengthInSamples?count-done:std::min(count-done,pageFrames-int(position%pageFrames));
            if (onset && position < reservedStart) chunk = int(std::min<int64>(chunk, reservedStart - position));
            bool copied=position<0||position>=lengthInSamples;
            if(!copied) {
                auto &page=pages[size_t((position/pageFrames)%pageCount)];
                const auto readers=page.readers.fetch_add(1,std::memory_order_acquire);
                if((readers&writing)==0) {
                    const auto first=page.first.load(std::memory_order_relaxed);
                    if(first>=0 && position>=first && position-first+chunk<=pageFrames) {
                        for(int ch=0;output && ch<channels;++ch)if(output[ch]) {
                            auto *destination=reinterpret_cast<float*>(output[ch])+offset+done;
                            if(ch<page.pcm.getNumChannels())FloatVectorOperations::copy(destination,page.pcm.getReadPointer(ch,int(position-first)),chunk);
                            else FloatVectorOperations::clear(destination,chunk);
                        }
                        copied=true;result.decoded &= page.decoded;
                    }
                }
                page.readers.fetch_sub(1,std::memory_order_release);
            }
            if(!copied || position<0 || position>=lengthInSamples)
                for(int ch=0;output && ch<channels;++ch)if(output[ch])FloatVectorOperations::clear(reinterpret_cast<float*>(output[ch])+offset+done,chunk);
            result.complete &= copied;done+=chunk;
        }
        return result;
    }
    int useTimeSlice()override {
        // A cancelled or uncommitted cue cannot start a disk read on this
        // worker. Only the actual playback callback activates its delegate.
        if (!enabled.load(std::memory_order_acquire)) {
            reportUrgency(false);
            return 10;
        }
        const auto at=requested.load(std::memory_order_relaxed);
        const auto forward = at >= reservedStart && at < reservedEnd ? reservedEnd : at;
        const auto base = forward / pageFrames * pageFrames;
        updateUrgency(at, forward);
        // Prioritize the exact requested page, then its forward read-ahead.
        // Use every slot: one backward page and the remaining forward pages.
        // The extra forward page covers unaligned reads plus interpolation tails.
        // While auditioning a new USB position, fill the playable prefix first.
        // Once it keeps playing, resume the full reserve and the backwards page.
        const int forwardPages = pageCount - 1;
        const int targetPages = forwardPageLimit(at);
        const int workPages = targetPages == forwardPages ? pageCount : targetPages;
        for(int distance=0;distance<workPages;++distance) {
            const auto wanted=distance==pageCount-1?base-pageFrames:base+int64(distance)*pageFrames;
            if(wanted<0 || wanted>=lengthInSamples)continue;
            const auto newest = requested.load(std::memory_order_relaxed);
            const auto newestForward = newest >= reservedStart && newest < reservedEnd ? reservedEnd : newest;
            if (newestForward / pageFrames * pageFrames != base) return 0;
            // The immutable onset belongs to StreamingReader. Fill from its
            // exact end, including the suffix of an unaligned first page.
            const auto first = at >= reservedStart && wanted + pageFrames > reservedEnd
                ? std::max(wanted, reservedEnd) : wanted;
            if (at >= reservedStart && at < reservedEnd && wanted + pageFrames <= reservedEnd) continue;
            if (first >= lengthInSamples) continue;
            auto &page=pages[size_t((wanted/pageFrames)%pageCount)];
            if (page.first.load(std::memory_order_acquire) == first &&
                (page.decoded || int32(Time::getMillisecondCounter() - page.retryAt) < 0)) continue;
            uint32 empty=0;
            if(!page.readers.compare_exchange_strong(empty,writing,std::memory_order_acquire))return 1;
            page.first.store(-1,std::memory_order_release);
            bool attempted = false;
            try {
                // Reserve on the producer. Inactive cues need no second full
                // allocation before their forward window is requested.
                if (page.pcm.getNumSamples() == 0) page.pcm.setSize(int(numChannels), pageFrames);
                page.pcm.clear();
                {
                    std::optional<audio::DiskIOActivity::Operation> read;
                    if (!metersFileReads(*source)) read.emplace(audio::diskIOActivity);
                    const auto position = requested.load(std::memory_order_relaxed);
                    const auto current = position >= reservedStart && position < reservedEnd ? reservedEnd : position;
                    attempted = enabled.load(std::memory_order_acquire) && current / pageFrames * pageFrames == base;
                    page.decoded = attempted &&
                        source->read(page.pcm.getArrayOfWritePointers(), int(numChannels), first, int(wanted + pageFrames - first));
                }
                // JUCE skips fixed-to-float conversion on failure. Such bytes
                // cannot be published as usable partial floating-point PCM.
                if(!page.decoded && !source->usesFloatingPointData)page.pcm.clear();
            }
            catch(...) {page.decoded=false;page.pcm.clear();}
            const auto latest = requested.load(std::memory_order_relaxed);
            const auto latestForward = latest >= reservedStart && latest < reservedEnd ? reservedEnd : latest;
            if (attempted && enabled.load(std::memory_order_acquire) &&
                latestForward / pageFrames * pageFrames == base && page.pcm.getNumSamples() != 0) {
                page.retryAt = Time::getMillisecondCounter() + 50;
                page.first.store(first,std::memory_order_release);
            }
            // Preserve readers which observed the writer bit and are still
            // releasing their rejected leases; storing zero loses those counts.
            page.readers.fetch_sub(writing,std::memory_order_release);
            updateUrgency(latest, latestForward);
            if (latestForward / pageFrames * pageFrames != base) return 0;
            return page.decoded ? 0 : 50;
        }
        return 2;
    }
};
}
