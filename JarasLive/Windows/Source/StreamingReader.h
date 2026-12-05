#pragma once
#include "Common.h"
#include "RealtimeBufferedReader.h"
#include "../../Core/Audio/SequentialMediaFile.hpp"
namespace catlive {
// A timeline can reference thousands of files without keeping every file open
// or allocating read-ahead buffers for songs that are not playing. Disk access
// and cache retirement run outside the device callback. Inactive timeline files
// never enter the high-priority read-ahead queue.
class StreamingReader final : public AudioFormatReader {
  public:
    class Service final : private Thread {
      public:
        Service(AudioFormatManager& manager, TimeSliceThread& worker)
            : Thread("CatLive media activation"), formats(manager), fillThread(worker) {
            for (std::size_t i = 0; i < preparedFill.size(); ++i) {
                preparedFill[i] = std::make_unique<TimeSliceThread>("CatLive prepared media " + String(int(i + 1)));
                preparedFill[i]->startThread(Priority::high);
            }
            startThread(Priority::normal);
        }
        ~Service() override { stop(); }
        // The source context outlives its readers. Stop activation before either
        // fill worker, so no new delegates can be added during shutdown.
        void stop() {
            signalThreadShouldExit(); notify(); stopThread(-1);
            for (auto &worker : preparedFill) worker->stopThread(-1);
        }
        bool urgentRefillPending() const noexcept { return urgentRefills.load(std::memory_order_relaxed) != 0; }
        bool isExternalMedia(const File& file) {
#if JUCE_WINDOWS
            const auto mount = audio::SequentialMediaFile::volumeRoot(
                std::filesystem::path(file.getFullPathName().toWideCharPointer()));
            if (mount.empty()) return false;
            const ScopedLock guard(volumeLock);
            const auto found = externalVolumes.find(mount);
            if (found != externalVolumes.end()) return found->second;
            const auto external = audio::SequentialMediaFile::isExternalVolume(mount);
            externalVolumes.emplace(mount, external);
            return external;
#else
            return false;
#endif
        }
        void setPlaybackActive(bool playing) noexcept {
            const bool previouslyPlaying = playbackActive.exchange(playing);
            if (playing) pauseDeadline.store(0);
            else if (previouslyPlaying)
                pauseDeadline.store(Time::getMillisecondCounter() + uint32(
                    std::chrono::duration_cast<std::chrono::milliseconds>(audio::mediaPauseWarmth).count()));
        }
      private:
        friend class StreamingReader;
        AudioFormatManager& formats;
        TimeSliceThread& fillThread;
        // Independent streams have one producer each. A slow read on one
        // worker leaves the other prepared streams able to refill.
        std::array<std::unique_ptr<TimeSliceThread>, 4> preparedFill;
        std::atomic<unsigned> nextPreparedWorker{0};
        std::atomic<bool> playbackActive{false};
        std::atomic<unsigned> urgentRefills{0};
#if JUCE_WINDOWS
        CriticalSection volumeLock;
        std::map<std::filesystem::path, bool> externalVolumes;
#endif
        std::atomic<uint32> pauseDeadline{0};
        TimeSliceThread &preparedWorker() {
            return *preparedFill[nextPreparedWorker.fetch_add(1, std::memory_order_relaxed) % preparedFill.size()];
        }
        CriticalSection clientsLock;
        std::vector<StreamingReader*> clients;
        void add(StreamingReader* reader) {
            const ScopedLock guard(clientsLock);
            clients.push_back(reader);
        }
        void remove(StreamingReader* reader) {
            // Destruction is off the audio thread. Wait until any outstanding
            // activation has finished before releasing its reader/format refs.
            const ScopedLock guard(clientsLock);
            clients.erase(std::remove(clients.begin(), clients.end(), reader), clients.end());
        }
        void run() override;
    };
    struct Metadata {
        String format;
        double sampleRate = 0;
        int64 frames = 0;
        unsigned int channels = 0;
        std::shared_ptr<const native::MP3Preparation> mp3;
        Metadata() = default;
        Metadata(const AudioFormatReader& reader) : format(reader.getFormatName()),
            sampleRate(reader.sampleRate), frames(reader.lengthInSamples), channels(reader.numChannels) {}
    };
    StreamingReader(const File& path, const AudioFormatReader& metadata,
                    Service& worker)
        : StreamingReader(path, Metadata(metadata), worker) {}
    StreamingReader(const File& path, const Metadata& metadata,
                    Service& worker)
        : AudioFormatReader(nullptr, metadata.format), file(path), service(worker), mp3(metadata.mp3), external(service.isExternalMedia(path)) {
        sampleRate = metadata.sampleRate; lengthInSamples = metadata.frames;
        numChannels = metadata.channels; bitsPerSample = 32; usesFloatingPointData = true;
        service.add(this);
    }
    ~StreamingReader() override { service.remove(this); }
    void setOffline(bool value, bool directRead = false) { offline.store(value); directOffline.store(value && directRead); }
    void request(int64 position) noexcept {
        if (directOffline.load(std::memory_order_relaxed)) return;
        requested.store(jlimit(int64(0), std::max(int64(0), lengthInSamples - 1), position));
        lastDemand.store(Time::getMillisecondCounter());
    }
    // Audio callback: reserve the nearest upcoming edit independently of the
    // forward decoder. A trimmed half can jump far ahead in the same MP3.
    void requestUpcoming(int64 position, double distance, uint64 block) noexcept {
        if (offline.load(std::memory_order_relaxed)) return;
        if (upcomingBlock != block) { upcomingBlock = block; upcomingDistance = std::numeric_limits<double>::infinity(); }
        if (distance >= upcomingDistance) return;
        upcomingDistance = distance;
        upcomingPosition.store(std::max<int64>(0, position));
        upcomingDemand.store(Time::getMillisecondCounter());
        request(position);
    }
    bool ready(int64 position, int count = 4096) {
        ReadAccess access(*this);
        for (auto &slot : publishedPinned) {
            const auto *cache = slot.load(std::memory_order_seq_cst);
            if (cache && cache->contains(position, int(std::min<int64>(count, std::max<int64>(0, lengthInSamples - position)))))
                return true;
        }
        return access.current && probeAt(*access.current, position, count);
    }
    bool cached() const noexcept { return resident.load(); }
    double playOnsetSeconds() const noexcept {
        return double((external ? 3 : 2) * 4096) / sampleRate;
    }
    double transitionSeconds(bool startup) const noexcept {
        return startup && external && sampleRate > 0 ? double(3 * 4096) / sampleRate : audio::mediaPrerollSeconds;
    }
    bool urgentRefillPending() const noexcept { return service.urgentRefillPending(); }
    bool transitionReady(int64 at, int count, bool loop = false) {
        at=std::max<int64>(0,at);
        if(at>=lengthInSamples)return true;
        ReadAccess access(*this);
        for(int slot=loop?1:0;slot<2;++slot) {
            const auto *cache=publishedPinned[slot].load(std::memory_order_seq_cst);
            // The callback can reach a few samples past the queued destination.
            // Requiring another full second from that point would reject the
            // already decoded onset and unnecessarily seek every file again.
            if(cache && cache->contains(at,int(std::min<int64>(count,lengthInSamples-at))))return true;
        }
        return false;
    }
    void keepTransitionWarm(bool loop=false) {
        if(loop)keepLoopReserve=true;
        pinnedDemand[loop?1:0]=Time::getMillisecondCounter();
    }
    // Control thread only. Decode the destination independently: probing the
    // active forward reader here would evict audio still being played before
    // the seek is committed. Two slots keep a loop start pinned across seeks.
    bool prepareTransition(int64 at, int count, bool loop = false, int reserve = -1,
                           const std::function<bool()>& cancelled = {}, bool playOnset = false) {
        if (cancelled && cancelled()) return false;
        if (reserve >= 2 && reserve < 4) pinnedDemand[reserve] = Time::getMillisecondCounter();
        else keepTransitionWarm(loop);
        if (loop) keepLoopReserve.store(true);
        at = std::max<int64>(0, at);
        if (at >= lengthInSamples) return true;
        const int slot = reserve >= 2 && reserve < 4 ? reserve : loop ? 1 : 0;
        // Interactive Play gates on a common onset. The forward stream takes
        // over at its exact end. Explicit loop and queued reserves stay pinned.
        const auto reserveFrames = playOnset && !loop ? int64(count)
            : std::max<int64>(count, int64(std::llround(sampleRate * transitionSeconds(!loop && reserve < 0))));
        const auto wanted = int(std::min<int64>(lengthInSamples - at, reserveFrames));
        const ScopedLock guard(lock);
        if (cancelled && cancelled()) return false;
        if (pinned[slot] && pinned[slot]->contains(at, wanted)) return true;
        // Decode the onset on the preparation worker, then transfer that same
        // decoder and its exact MP3 checkpoints to the forward stream. Creating
        // another cold decoder would repeat the prefix on the serial fill queue
        // and could leave the source silent when its onset reserve expires.
        if (!transitionDecoder) {
            ++transitionOpens;
            transitionDecoder.reset(openStreamingAudio(service.formats, file, cancelled, mp3));
        }
        if (!transitionDecoder || (cancelled && cancelled())) return false;
        auto next = std::make_unique<Pinned>(at, int(numChannels), wanted);
        try {
            std::optional<audio::DiskIOActivity::Operation> read;
            if (!metersFileReads(*transitionDecoder)) read.emplace(audio::diskIOActivity);
            if (!readStreamingAudio(*transitionDecoder, next->pcm, at, cancelled)) {
                if (!cancelled || !cancelled()) transitionDecoder.reset();
                return false;
            }
        } catch (...) {
            // A removal or short read on USB invalidates this decoder. A retry
            // opens the path again and can never publish partial onset PCM.
            transitionDecoder.reset();
            return false;
        }
        if (cancelled && cancelled()) return false;
        next->forward = std::make_unique<RealtimeBufferedReader>(transitionDecoder.release(), service.preparedWorker(),
                                                                 std::max(131072, wanted), at, at + wanted,
                                                                 &service.urgentRefills, bool(cancelled), &next->pcm,
                                                                 external && !loop && reserve < 0 && bool(cancelled));
        next->forward->setReadTimeout(0);
        if (pinned[slot]) retiredPinned.push_back(std::move(pinned[slot]));
        pinned[slot] = std::move(next);
        publishedPinned[slot].store(pinned[slot].get(), std::memory_order_seq_cst);
        RealtimeBufferedReader *empty = nullptr;
        if (published.compare_exchange_strong(empty, pinned[slot]->forward.get(), std::memory_order_seq_cst)) {
            request(at);
            resident.store(true);
        }
        return true;
    }
    void clearLoopReserve() {
        // The old loop may still render while the next destination is being
        // prepared. Retire its reserve only after that source becomes idle.
        keepLoopReserve.store(false);
    }
    // Demand is published by the callback while the service examines it. A
    // newer timestamp must remain recent even if it crosses the service's
    // clock snapshot; unsigned subtraction alone makes it appear ~49 days old.
    // The half-range comparison also preserves normal millisecond-counter wrap.
    static bool demandExpired(uint32 timestamp, uint32 now) noexcept {
        const auto age = uint32(now - timestamp);
        return age > 2000 && age < 0x80000000u;
    }
    std::atomic<uint64> cacheMisses{0}, inactiveMisses{0};
    std::atomic<uint64> fallbackOpens{0}, transitionOpens{0};
    bool readSamples(int* const* destination, int channels, int offset, int64 at, int count) override {
        if (at >= lengthInSamples) {
            for (int c = 0; c < channels; ++c) if (destination[c])
                FloatVectorOperations::clear(reinterpret_cast<float *>(destination[c]) + offset, count);
            return true;
        }
        if (directOffline.load()) {
            // Offline rendering owns a decoder and a sequential PCM cache. It
            // must not wait for the realtime read-ahead thread on every fill.
            const ScopedLock guard(lock);
            if (!offlineDecoder) offlineDecoder.reset(service.formats.createReaderFor(file));
            if (!offlineDecoder) { ++inactiveMisses; return false; }
            if (offlineStart < 0 || at < offlineStart || at + count > offlineStart + offlinePCM.getNumSamples()) {
                offlinePCM.setSize(int(numChannels), std::max(65536, count), false, false, true);
                if (!offlineDecoder->read(offlinePCM.getArrayOfWritePointers(), int(numChannels), at, offlinePCM.getNumSamples())) {
                    offlineStart = -1; ++cacheMisses; return false;
                }
                offlineStart = at;
            }
            for (int c = 0; c < channels; ++c) if (destination[c]) {
                auto *out = reinterpret_cast<float *>(destination[c]) + offset;
                if (c < offlinePCM.getNumChannels()) FloatVectorOperations::copy(out, offlinePCM.getReadPointer(c, int(at - offlineStart)), count);
                else FloatVectorOperations::clear(out, count);
            }
            return true;
        }
        request(at);
        const bool exporting = offline.load();
        ReadAccess access(*this);
        if (!exporting) for (auto &slot : publishedPinned) {
            const auto *cache = slot.load(std::memory_order_seq_cst);
            if (!cache || !cache->contains(at, 1)) continue;
            // Enter this prepared stream only when its reserved PCM is actually
            // consumed. Preparing a future seek must not move the outgoing head.
            // Its owner remains alive even after the onset slot is replaced.
            access.current = cache->forward.get();
            if (auto *previous = published.exchange(access.current, std::memory_order_seq_cst);
                previous && previous != access.current) previous->park();
            // Complete publication before releasing ReadAccess. Reclamation
            // detects a retired reserve adopted by an already active callback.
            selectionRevision.fetch_add(1, std::memory_order_seq_cst);
            resident.store(true);
            access.current->notePlaybackDemand(at);
            const bool ok = access.current->readSamples(destination, channels, offset, at, count);
            if (!ok) ++cacheMisses;
            return ok;
        }
        if (exporting) {
            // Export may wait for disk; it must never lose a block merely
            // because the cache worker holds the metadata lock.
            const ScopedLock guard(lock);
            ensureReader();
            // Opening a slow file can outlast the idle deadline. Acquire its
            // pointer while still holding the owner lock; the read guard is
            // already active if the service withdraws it immediately after.
            access.current = published.load(std::memory_order_seq_cst);
        }
        // MSVC's atomic shared_ptr functions use a process-wide lock. Publish a
        // raw pointer instead; the worker owns all delegates and only reclaims
        // retired readers after every guarded read has left. The callback never
        // changes ownership, waits for the publication lock, or deletes a file.
        if (access.current) {
            access.current->setReadTimeout(exporting ? 5000 : 0);
            access.current->notePlaybackDemand(at);
            const bool ok = access.current->readSamples(destination, channels, offset, at, count);
            if (!ok) ++cacheMisses;
            return ok;
        }
        ++inactiveMisses;
        for (int c = 0; c < channels; ++c)
            if (destination[c]) FloatVectorOperations::clear(reinterpret_cast<float*>(destination[c]) + offset, count);
        return false;
    }
  private:
    File file;
    Service& service;
    std::shared_ptr<const native::MP3Preparation> mp3;
    const bool external;
    CriticalSection lock;
    struct Pinned {
        int64 first;
        AudioBuffer<float> pcm;
        std::unique_ptr<RealtimeBufferedReader> forward;
        Pinned(int64 start, int channels, int count) : first(start), pcm(channels, count) {}
        bool contains(int64 at, int count) const { return at >= first && at - first + count <= pcm.getNumSamples(); }
    };
    std::unique_ptr<Pinned> pinned[4];
    std::atomic<Pinned *> publishedPinned[4]{};
    std::atomic<bool> keepLoopReserve{false};
    std::atomic<uint32> pinnedDemand[4]{};
    std::vector<std::unique_ptr<Pinned>> retiredPinned;
    // Ownership is only touched under lock, outside the device callback.
    std::unique_ptr<RealtimeBufferedReader> reader;
    std::unique_ptr<AudioFormatReader> transitionDecoder; // Worker-only, protected by lock.
    std::unique_ptr<AudioFormatReader> offlineDecoder;
    AudioBuffer<float> offlinePCM;
    int64 offlineStart = -1;
    std::vector<std::unique_ptr<RealtimeBufferedReader>> retired;
    std::atomic<RealtimeBufferedReader*> published{nullptr};
    std::atomic<uint64> selectionRevision{0};
    std::atomic<uint32> activeReads{0};
    static_assert(std::atomic<RealtimeBufferedReader*>::is_always_lock_free &&
                  std::atomic<uint32>::is_always_lock_free && std::atomic<uint64>::is_always_lock_free,
                  "Streaming reader publication must not take a library lock");
    struct ReadAccess {
        explicit ReadAccess(StreamingReader& value) noexcept : owner(value) {
            // Keep the increment, pointer load, withdrawal, and zero-read test
            // in one sequential order. A read that sees the old pointer has
            // already incremented before withdrawal; a later read sees null.
            owner.activeReads.fetch_add(1, std::memory_order_seq_cst);
            current = owner.published.load(std::memory_order_seq_cst);
        }
        ~ReadAccess() noexcept { owner.activeReads.fetch_sub(1, std::memory_order_seq_cst); }
        ReadAccess(const ReadAccess&) = delete;
        ReadAccess& operator=(const ReadAccess&) = delete;
        StreamingReader& owner;
        RealtimeBufferedReader* current = nullptr;
    };
    std::atomic<int64> requested{-1}, upcomingPosition{-1};
    std::atomic<uint32> upcomingDemand{0};
    int64 preparedUpcomingPosition = -1; // service-thread only
    int upcomingSlot = 3;
    uint64 upcomingBlock = std::numeric_limits<uint64>::max(); // callback-owned
    double upcomingDistance = std::numeric_limits<double>::infinity();
    std::atomic<uint32> lastDemand{0};
    std::atomic<bool> offline{false}, directOffline{false}, resident{false};
    uint32 lastOpenAttempt = 0;
    bool attemptedOpen = false;
    void ensureReader() {
        if (published.load(std::memory_order_seq_cst)) return;
        const auto at = requested.load();
        for (const auto &cache : pinned) if (cache && cache->contains(at, 1)) {
            RealtimeBufferedReader *empty = nullptr;
            published.compare_exchange_strong(empty, cache->forward.get(), std::memory_order_seq_cst);
            resident.store(true);
            return;
        }
        if (!reader) {
            ++fallbackOpens;
            std::unique_ptr<AudioFormatReader> source(openStreamingAudio(service.formats, file, {}, mp3));
            if (!source) return;
            reader = std::make_unique<RealtimeBufferedReader>(source.release(), service.fillThread,
                                                               std::max(131072, int(std::ceil(sampleRate * audio::mediaPrerollSeconds))),
                                                               std::max<int64>(0, at), 0, &service.urgentRefills);
            reader->setReadTimeout(0);
        }
        // Opening a cold file may overlap adoption of a prepared stream. Never
        // overwrite that selection or hint it with this fallback's old position.
        RealtimeBufferedReader *empty = nullptr;
        published.compare_exchange_strong(empty, reader.get(), std::memory_order_seq_cst);
        resident.store(true);
    }
    bool probeAt(RealtimeBufferedReader& current, int64 at, int count = 1) {
        // Updating the delegate's read position also schedules its next block.
        current.activate(at);
        AudioBuffer<float> probe(2, count);
        return current.read(&probe, 0, count, at, true, true);
    }
    static bool demandExpired(const std::atomic<uint32>& timestamp) noexcept {
        // Read publication first so a simultaneous callback cannot give this
        // check a timestamp from after its own clock snapshot.
        const auto demandedAt = timestamp.load(std::memory_order_relaxed);
        return demandExpired(demandedAt, Time::getMillisecondCounter());
    }
    void serviceDemand() {
        if (directOffline.load(std::memory_order_relaxed)) return;
        if (directOffline.load()) return;
        const ScopedTryLock guard(lock);
        if (!guard.isLocked()) return;
        // Keep this exact order, paired with callback store -> revision -> guard
        // release. A pre-existing callback may adopt a retired reserve after
        // this selection snapshot; its revision must then invalidate cleanup.
        // Readers entering after the zero check can only use this protected
        // selection or still-published reserves, whose owners stay under lock.
        const auto revision = selectionRevision.load(std::memory_order_seq_cst);
        const auto *selected = published.load(std::memory_order_seq_cst);
        if (activeReads.load(std::memory_order_seq_cst) == 0 &&
            selectionRevision.load(std::memory_order_seq_cst) == revision) {
            retired.erase(std::remove_if(retired.begin(), retired.end(), [=](const auto& old) {
                return old.get() != selected;
            }), retired.end());
            retiredPinned.erase(std::remove_if(retiredPinned.begin(), retiredPinned.end(), [=](const auto& old) {
                return old->forward.get() != selected;
            }), retiredPinned.end());
            if (reader && reader.get() != selected) retired.push_back(std::move(reader));
        }
        const auto at = requested.load();
        const auto future = upcomingPosition.load();
        const bool upcoming = future >= 0 && !demandExpired(upcomingDemand);
        if (!upcoming) {
            for (int slot=2; slot<4; ++slot) {
                publishedPinned[slot].store(nullptr, std::memory_order_seq_cst);
                if (pinned[slot]) retiredPinned.push_back(std::move(pinned[slot]));
            }
            preparedUpcomingPosition = -1;
        }
        if (at < 0 || demandExpired(lastDemand)) {
            if(demandExpired(pinnedDemand[0])) {
                if (!keepLoopReserve.load()) transitionDecoder.reset();
                publishedPinned[0].store(nullptr, std::memory_order_seq_cst);
                if (pinned[0]) retiredPinned.push_back(std::move(pinned[0]));
            }
            if (!keepLoopReserve.load()) {
                publishedPinned[1].store(nullptr, std::memory_order_seq_cst);
                if (pinned[1]) retiredPinned.push_back(std::move(pinned[1]));
            }
            published.store(nullptr, std::memory_order_seq_cst);
            if (reader) retired.push_back(std::move(reader));
            resident.store(false);
            return;
        }
        if (!published.load(std::memory_order_seq_cst)) {
            const auto now = Time::getMillisecondCounter();
            if (attemptedOpen && uint32(now - lastOpenAttempt) < 100) return;
            attemptedOpen = true;
            lastOpenAttempt = now;
            ensureReader();
        }
        if (upcoming) {
            // The previous onset is now audible. Keep it pinned while preparing
            // the following cut, until the forward decoder catches up.
            if (future != preparedUpcomingPosition) {
                upcomingSlot = upcomingSlot == 2 ? 3 : 2;
                preparedUpcomingPosition = future;
            }
            const auto obsolete = [&] {
                return upcomingPosition.load() != future || demandExpired(upcomingDemand) || service.urgentRefillPending();
            };
            if (!obsolete()) prepareTransition(future, 4096, false, upcomingSlot, obsolete);
        }
    }
};
inline void StreamingReader::Service::run() {
    std::vector<std::unique_ptr<audio::SequentialMediaFile>> pauseProbes;
    bool inspectedPause = false;
    while (!threadShouldExit()) {
        const auto now = Time::getMillisecondCounter();
        const auto deadline = pauseDeadline.load();
        const bool paused = !playbackActive.load() && deadline != 0 && int32(deadline - now) > 0;
        std::vector<File> candidates;
        {
            const ScopedLock guard(clientsLock);
            for (auto* reader : clients) {
                if (threadShouldExit()) break;
                if (paused && !inspectedPause && reader->requested.load() >= 0 &&
                    !StreamingReader::demandExpired(reader->lastDemand) && reader->file.hasFileExtension("wav;wave"))
                    candidates.push_back(reader->file);
                reader->serviceDemand();
            }
        }
        if (!paused) {
            inspectedPause = false;
            pauseProbes.clear();
        } else if (!inspectedPause) {
            inspectedPause = true;
            std::set<std::filesystem::path> volumes;
            for (const auto &file : candidates) try {
                const std::filesystem::path path(file.getFullPathName().toWideCharPointer());
                const auto mount = audio::SequentialMediaFile::volumeRoot(path);
                if (!mount.empty() && volumes.insert(mount).second && audio::SequentialMediaFile::isExternalVolume(mount))
                    pauseProbes.push_back(std::make_unique<audio::SequentialMediaFile>(path));
            } catch (...) {} // Disconnected media retires normally.
        }
        if (paused && !playbackActive.load())
            for (auto &probe : pauseProbes) probe->keepWarm();
        wait(20);
    }
}
}
