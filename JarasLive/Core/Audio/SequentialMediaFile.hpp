#pragma once

#include "DiskIOActivity.hpp"
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cwchar>
#include <cstring>
#include <filesystem>
#include <map>
#include <memory>
#include <mutex>
#include <stdexcept>
#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <winioctl.h>
#else
#include <cerrno>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#endif
#if CATLIVE_STORAGE_LATENCY_TEST
#include <cstdlib>
#include <thread>
#endif

namespace catlive::audio {
inline constexpr std::size_t mediaReadBytes = 256 * 1024;
inline constexpr double mediaPrerollSeconds = 2;
inline constexpr auto mediaPauseWarmth = std::chrono::seconds(12);
inline constexpr auto mediaKeepWarmInterval = std::chrono::milliseconds(500);

// After a live jump, grow the reserve only as the new position is consumed.
// Keep at least half a second available during the first quarter second.
inline int seekReadAheadPages(double playedFrames, double sampleRate, int pageFrames, int onsetPages, int fullPages) {
    const int initial = std::max(onsetPages, 1 + int(std::ceil(sampleRate * 0.5 / pageFrames)));
    const double growth = std::max(0.0, playedFrames - sampleRate * 0.25) * 2.0 / pageFrames;
    return std::min(fullPages, initial + int(std::min(growth, double(fullPages))));
}

// Serialized disk-worker input. Decoders can ask for arbitrary byte ranges,
// but sequential reads are served from one reusable 256 KiB window.
class SequentialMediaFile {
  public:
    explicit SequentialMediaFile(const std::filesystem::path &path)
#if !defined(_WIN32)
        : filePath(path)
#endif
    {
#if defined(_WIN32)
        handle = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                             nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_SEQUENTIAL_SCAN, nullptr);
        if (handle == INVALID_HANDLE_VALUE) throw std::runtime_error("Unable to open audio stream.");
        BY_HANDLE_FILE_INFORMATION info{};
        if (!GetFileInformationByHandle(handle, &info)) {
            CloseHandle(handle);
            throw std::runtime_error("Unable to inspect audio stream.");
        }
        length = (std::uint64_t(info.nFileSizeHigh) << 32) | info.nFileSizeLow;
        volumeID = info.dwVolumeSerialNumber;
        // As on macOS (PreparedDiskInput), the reader's own window is the only
        // read-ahead for external media. Cache-manager speculation on every USB
        // stem after a jump only adds traffic the transport never consumes.
        if (externalVolumeCached(path, volumeID)) {
            const auto direct = ReOpenFile(handle, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                           FILE_FLAG_RANDOM_ACCESS);
            if (direct != INVALID_HANDLE_VALUE) { CloseHandle(handle); handle = direct; }
        }
#else
        handle = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
        if (handle < 0) throw std::runtime_error("Unable to open audio stream.");
        struct stat info{};
        if (fstat(handle, &info) != 0 || !S_ISREG(info.st_mode) || info.st_size < 0) {
            ::close(handle);
            throw std::runtime_error("Unable to inspect audio stream.");
        }
        length = std::uint64_t(info.st_size);
        volumeID = std::uint64_t(info.st_dev);
#if defined(F_RDAHEAD)
        (void)fcntl(handle, F_RDAHEAD, 1);
#endif
#endif
    }
    ~SequentialMediaFile() {
#if defined(_WIN32)
        CloseHandle(handle);
#else
        ::close(handle);
#endif
    }
    SequentialMediaFile(const SequentialMediaFile&) = delete;
    SequentialMediaFile& operator=(const SequentialMediaFile&) = delete;

    std::uint64_t size() const noexcept { return length; }
    std::uint64_t volume() const noexcept { return volumeID; }
    template<class Cancelled>
    std::size_t readAt(std::uint64_t offset, void *destination, std::size_t bytes, Cancelled cancelled,
                       std::size_t randomReadAhead = mediaReadBytes, bool growSequentialWindow = true, bool alignWindowEnd = false) {
        if (offset >= length || bytes == 0) return 0;
        auto *output = static_cast<unsigned char *>(destination);
        const auto total = std::size_t(std::min<std::uint64_t>(bytes, length - offset));
        for (std::size_t copied = 0; copied < total;) {
            if (cancelled()) return copied;
            if (offset < first || offset - first >= available) {
                if (!window) window = std::make_unique<unsigned char[]>(mediaReadBytes);
                // Grow the window only while the decoder actually advances through it.
                // A header probe followed by a short seek should not pull 256 KiB per stem.
                const bool sequential = growSequentialWindow && available && offset == first + available;
                const auto hint = sequential ? std::max(randomReadAhead, available * 2) : randomReadAhead;
                // The indexed MP3 reader already includes its codec history in
                // the supplied offset and walks forward. Round only the end so
                // subsequent packet pulls stay aligned without rereading the prefix.
                constexpr std::size_t alignment = 16 * 1024;
                const auto payload = std::min(mediaReadBytes, std::max(hint, total - copied));
                const auto remainder = (offset % alignment + payload) % alignment;
                const auto padding = alignWindowEnd && remainder ? alignment - remainder : 0;
                const auto requested = std::min<std::size_t>(mediaReadBytes, payload + padding);
                available = 0;
                first = offset;
                const auto size = std::size_t(std::min<std::uint64_t>(requested, length - first));
                available = readNative(first, window.get(), size);
                if (available != size) {
                    available = 0;
                    throw std::runtime_error("Audio stream ended before its declared size.");
                }
            }
            const auto index = std::size_t(offset - first);
            const auto count = std::min(total - copied, available - index);
            std::memcpy(output + copied, window.get() + index, count);
            copied += count;
            offset += count;
        }
        return total;
    }
    std::size_t readAt(std::uint64_t offset, void *destination, std::size_t bytes) {
        return readAt(offset, destination, bytes, [] { return false; });
    }

    // Small metadata probes that must not evict the active read-ahead window.
    std::size_t readRange(std::uint64_t offset, void *destination, std::size_t count) {
        if (offset >= length || !count) return 0;
        return readNative(offset, static_cast<unsigned char *>(destination),
                          std::size_t(std::min<std::uint64_t>(count, length - offset)));
    }

    void disableKernelReadAhead() const noexcept {
#if defined(F_RDAHEAD) && !defined(_WIN32)
        (void)fcntl(handle, F_RDAHEAD, 0);
#endif
    }

    void releaseWindow() noexcept { window.reset(); available = 0; }
    // Request at most one small actual read per volume per interval. The
    // caller enables this only for a stopped, external media source.
    void keepWarm() const {
#if defined(_WIN32)
        if (length < 4096 || !takeWarmSlot(volumeID)) return;
        alignas(4096) unsigned char probe[4096];
        const auto offset = ((length - sizeof probe) / sizeof probe) * sizeof probe;
        FILE_STORAGE_INFO info{};
        if (!GetFileInformationByHandleEx(handle, FileStorageInfo, &info, sizeof info) ||
            info.LogicalBytesPerSector == 0 || sizeof probe % info.LogicalBytesPerSector != 0 ||
            info.PhysicalBytesPerSectorForPerformance > sizeof probe) return;
        const auto uncached = ReOpenFile(handle, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                         FILE_FLAG_NO_BUFFERING);
        if (uncached == INVALID_HANDLE_VALUE) return;
        LARGE_INTEGER at{};
        at.QuadPart = offset;
        DWORD count = 0;
        const DiskIOActivity::Operation operation(diskIOActivity);
        if (SetFilePointerEx(uncached, at, nullptr, FILE_BEGIN) &&
            ReadFile(uncached, probe, sizeof probe, &count, nullptr) && count != 0)
            keepAliveReads.fetch_add(1, std::memory_order_relaxed);
        CloseHandle(uncached);
#elif defined(F_NOCACHE)
        keepWarmFile(filePath, length, volumeID);
#endif
    }

#if !defined(_WIN32) && defined(F_NOCACHE)
    // Compressed readers can probe the same medium without keeping another
    // open descriptor or allocating a decode window.
    static void keepWarmFile(const std::filesystem::path &path, std::uint64_t length, std::uint64_t volume) {
        if (length < 4096 || !takeWarmSlot(volume)) return;
        alignas(4096) unsigned char probe[4096];
        const auto offset = ((length - sizeof probe) / sizeof probe) * sizeof probe;
        const int uncached = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
        if (uncached < 0) return;
        if (fcntl(uncached, F_NOCACHE, 1) == 0) {
            const DiskIOActivity::Operation operation(diskIOActivity);
            if (::pread(uncached, probe, sizeof probe, off_t(offset)) > 0)
                keepAliveReads.fetch_add(1, std::memory_order_relaxed);
        }
        ::close(uncached);
    }
#endif

#if defined(_WIN32)
    static std::filesystem::path volumeRoot(const std::filesystem::path &path) {
        wchar_t mount[MAX_PATH]{};
        return GetVolumePathNameW(path.c_str(), mount, MAX_PATH) ? std::filesystem::path(mount) : std::filesystem::path{};
    }
    static bool isExternalVolume(const std::filesystem::path &mount) {
        wchar_t volumeName[MAX_PATH]{};
        if (GetDriveTypeW(mount.c_str()) == DRIVE_REMOVABLE) return true;
        if (!GetVolumeNameForVolumeMountPointW(mount.c_str(), volumeName, MAX_PATH)) return false;
        const auto size = std::wcslen(volumeName);
        if (size == 0) return false;
        volumeName[size - 1] = L'\0';
        const auto volume = CreateFileW(volumeName, 0, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                        nullptr, OPEN_EXISTING, 0, nullptr);
        if (volume == INVALID_HANDLE_VALUE) return false;
        STORAGE_PROPERTY_QUERY query{};
        query.PropertyId = StorageDeviceProperty;
        query.QueryType = PropertyStandardQuery;
        unsigned char data[1024]{};
        DWORD got = 0;
        const bool ok = DeviceIoControl(volume, IOCTL_STORAGE_QUERY_PROPERTY, &query, sizeof query,
                                        data, sizeof data, &got, nullptr) != 0;
        // Thunderbolt/USB4 NVMe enclosures report BusTypeNvme, like an internal
        // SSD. Their hot-plug flag is what tells them apart, so they also get
        // the external preroll and keep-warm probes (as macOS does through
        // NSURLVolumeIsInternalKey).
        STORAGE_HOTPLUG_INFO hotplug{};
        DWORD hotplugBytes = 0;
        const bool pluggable = DeviceIoControl(volume, IOCTL_STORAGE_GET_HOTPLUG_INFO, nullptr, 0,
                                               &hotplug, sizeof hotplug, &hotplugBytes, nullptr) != 0 &&
                               hotplugBytes >= sizeof hotplug && (hotplug.DeviceHotplug || hotplug.MediaRemovable);
        CloseHandle(volume);
        if (pluggable) return true;
        STORAGE_DEVICE_DESCRIPTOR descriptor{};
        if (!ok || got < offsetof(STORAGE_DEVICE_DESCRIPTOR, RawPropertiesLength)) return false;
        std::memcpy(&descriptor, data, std::min<std::size_t>(got, sizeof descriptor));
        return descriptor.BusType == BusTypeUsb || descriptor.BusType == BusType1394 ||
               descriptor.BusType == BusTypeSd || descriptor.BusType == BusTypeMmc || descriptor.RemovableMedia;
    }
#endif

    static inline std::atomic<std::uint64_t> readCalls{0}, readBytes{0}, largestRead{0}, keepAliveReads{0};

  private:
#if defined(_WIN32)
    // Classify each volume once; the storage query opens the device.
    static bool externalVolumeCached(const std::filesystem::path &path, std::uint64_t volume) {
        static std::mutex mutex;
        static std::map<std::uint64_t, bool> volumes;
        {
            std::lock_guard<std::mutex> lock(mutex);
            if (const auto found = volumes.find(volume); found != volumes.end()) return found->second;
        }
        const auto mount = volumeRoot(path);
        const bool external = !mount.empty() && isExternalVolume(mount);
        std::lock_guard<std::mutex> lock(mutex);
        return volumes.emplace(volume, external).first->second;
    }
#endif
#if defined(_WIN32)
    HANDLE handle = INVALID_HANDLE_VALUE;
#else
    const std::filesystem::path filePath;
    int handle = -1;
#endif
    std::uint64_t length = 0, volumeID = 0, first = 0;
    std::size_t available = 0;
    std::unique_ptr<unsigned char[]> window;

    static bool takeWarmSlot(std::uint64_t volume) {
        using Clock = std::chrono::steady_clock;
        static std::mutex mutex;
        static std::map<std::uint64_t, Clock::time_point> volumes;
        const auto now = Clock::now();
        std::lock_guard<std::mutex> lock(mutex);
        for (auto it = volumes.begin(); it != volumes.end();) {
            if (now - it->second > mediaPauseWarmth) it = volumes.erase(it);
            else ++it;
        }
        auto &last = volumes[volume];
        if (now - last < mediaKeepWarmInterval) return false;
        last = now;
        return true;
    }

    std::size_t readNative(std::uint64_t position, unsigned char *destination, std::size_t count) {
        const DiskIOActivity::Operation operation(diskIOActivity);
#if CATLIVE_STORAGE_LATENCY_TEST
        if (std::getenv("CATLIVE_TEST_STORAGE_LATENCY"))
            std::this_thread::sleep_for(std::chrono::milliseconds(150));
#endif
        readCalls.fetch_add(1, std::memory_order_relaxed);
        auto largest = largestRead.load(std::memory_order_relaxed);
        while (count > largest && !largestRead.compare_exchange_weak(largest, count, std::memory_order_relaxed)) {}
        std::size_t done = 0;
#if defined(_WIN32)
        LARGE_INTEGER at{};
        at.QuadPart = position;
        if (!SetFilePointerEx(handle, at, nullptr, FILE_BEGIN))
            throw std::runtime_error("Unable to seek audio stream.");
        while (done < count) {
            DWORD got = 0;
            if (!ReadFile(handle, destination + done, DWORD(count - done), &got, nullptr))
                throw std::runtime_error("Unable to read audio stream.");
            if (got == 0) break;
            done += got;
        }
#else
        while (done < count) {
            const auto got = ::pread(handle, destination + done, count - done, off_t(position + done));
            if (got < 0 && errno == EINTR) continue;
            if (got < 0) throw std::runtime_error("Unable to read audio stream.");
            if (got == 0) break;
            done += std::size_t(got);
        }
#endif
        readBytes.fetch_add(done, std::memory_order_relaxed);
        return done;
    }
};
}
