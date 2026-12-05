#pragma once
#include <cstdint>
#include <map>
#include <utility>

namespace jaras {
// A zero output channel preserves the channel carried by each message.
inline constexpr std::uint8_t routedMIDIStatus(std::uint8_t status, int outputChannel) noexcept {
    return outputChannel >= 1 && outputChannel <= 16 && status >= 0x80 && status < 0xf0
        ? static_cast<std::uint8_t>((status & 0xf0) | (outputChannel - 1)) : status;
}
// Owned by the MIDI output worker. Releases are scoped to one source even when
// multiple tracks or transport heads share a channel on the same device.
class DeviceNoteState {
    using Key = std::pair<std::uint64_t, unsigned>;
    std::map<Key, unsigned> held;
    std::map<unsigned, unsigned> totals;
    template<class Send> void releaseKey(decltype(held)::iterator it, unsigned count, Send send) {
        const unsigned key = it->first.second;
        auto total = totals.find(key);
        if ((total->second -= count) == 0) {
            const auto channel = std::uint8_t(key / 129), pitch = std::uint8_t(key % 129);
            if (pitch == 128) send(std::uint8_t(0xb0 | channel), 64, 0);
            else send(std::uint8_t(0x80 | channel), pitch, 0);
            totals.erase(total);
        }
        if ((it->second -= count) == 0) held.erase(it);
    }
public:
    template<class Send> void release(std::uint64_t source, Send send, int channel = -1) {
        auto it = held.lower_bound({source, 0});
        while (it != held.end() && it->first.first == source) {
            auto entry = it++;
            if (channel < 0 || unsigned(channel) == entry->first.second / 129)
                releaseKey(entry, entry->second, send);
        }
    }
    template<class Send> void message(std::uint64_t source, std::uint8_t status, std::uint8_t a, std::uint8_t b, Send send) {
        const unsigned kind = status & 0xf0, channel = status & 15;
        if (kind == 0xb0 && (a == 120 || a == 123)) { release(source, send, int(channel)); return; }
        const bool pedal = kind == 0xb0 && a == 64;
        if (kind != 0x80 && kind != 0x90 && !pedal) { send(status, a, b); return; }
        const unsigned key = channel * 129 + (pedal ? 128u : a);
        if (pedal ? b >= 64 : kind == 0x90 && b != 0) {
            auto& count = held[{source, key}];
            if (pedal && count) return;
            ++count;
            if (++totals[key] == 1) send(status, a, b);
        } else if (auto it = held.find({source, key}); it != held.end()) {
            releaseKey(it, 1, send);
        }
    }
    bool empty() const { return held.empty(); }
};
}
