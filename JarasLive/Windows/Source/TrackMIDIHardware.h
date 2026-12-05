#pragma once
#include "Common.h"
#include "../../Core/MIDI/DeviceNoteState.hpp"
#include <array>

namespace catlive {
// The audio callback is the single producer. Endpoint discovery, note ownership
// and WinMM output use the existing MTC/Program Change worker and its open ports.
class TrackMIDIHardware {
public:
    using Token = std::uint64_t;
    struct Route {
        std::pair<std::string,std::string> device;
        int channel;
        bool operator==(const Route& other) const { return device == other.device && channel == other.channel; }
    };
    struct Destination {
        int id, channel;
        bool operator!=(const Destination& other) const { return id != other.id || channel != other.channel; }
    };
    using Routes = std::map<Token, Route>;
    static Token route(const jaras::Track& track) {
        if (!track.midiOutputDevice) return 0;
        return token(track.id + "/" + track.midiOutputDevice->identifier + "/" + std::to_string(track.midiOutputChannel.value_or(0)));
    }
    static Token token(const std::string& value) {
        Token hash = 14695981039346656037ull;
        for (unsigned char c : value) hash = (hash ^ c) * 1099511628211ull;
        return hash ? hash : 1;
    }
    static Routes routes(const jaras::Song& song) {
        Routes result;
        for (const auto& t : song.tracks) if (t.midiOutputDevice) {
            const auto& device = *t.midiOutputDevice;
            result[route(t)] = {{device.identifier,device.name},t.midiOutputChannel.value_or(0)};
        }
        return result;
    }
    // Resolve by name only for a project originating on a different platform.
    static String resolve(const std::pair<std::string,std::string>& target, const Array<MidiDeviceInfo>& devices) {
        const auto identifier = text(target.first);
        if (identifier.startsWith("windows:")) {
            const auto id = identifier.substring(8);
            for (const auto& d : devices) if (d.identifier == id) return id;
            return {};
        }
        String found;
        for (const auto& d : devices) if (d.name == text(target.second)) {
            if (found.isNotEmpty()) return {};
            found = d.identifier;
        }
        return found;
    }
    struct Message { Token route, source; double time; std::uint8_t status, a, b; };
    void push(Message message) noexcept {
        int i=0, n=0, j=0, m=0;
        fifo.prepareToWrite(1,i,n,j,m);
        if (!n) { overflow.store(true, std::memory_order_release); return; }
        ring[(size_t)i] = message; fifo.finishedWrite(1);
    }
    void reset() noexcept { overflow.store(true,std::memory_order_release); }
    void releaseRoute(Token route) noexcept { if (route) push({route,0,0,0,0,0}); }
    void append(Token route, Token source, const MidiBuffer& buffer, double blockMs, double msPerSample, int offset=0,
                bool includeNoteOn=true) noexcept {
        if (!route) return;
        for (const auto e : buffer) {
            if (e.numBytes<1 || e.numBytes>3 || e.data[0]<0x80 || e.data[0]>=0xf0) continue;
            if (!includeNoteOn && e.numBytes==3 && (e.data[0]&0xf0)==0x90 && e.data[2]) continue;
            push({route,source,blockMs+(offset+e.samplePosition)*msPerSample, e.data[0],
                std::uint8_t(e.numBytes>1?e.data[1]:0),std::uint8_t(e.numBytes>2?e.data[2]:0)});
        }
    }
    // Accessed only by the output worker.
    std::map<Token,Destination> destinations;
    template<class Send> void clearRoute(Token route, Send send) {
        const auto dest = destinations.find(route);
        if (dest==destinations.end()) return;
        auto sources = active.find(route);
        if (sources != active.end()) {
            for (auto source : sources->second) notes[dest->second.id].release(source,[&](auto s,auto a,auto b){send(dest->second.id,s,a,b);});
            active.erase(sources);
        }
        pending.erase(std::remove_if(pending.begin(),pending.end(),[&](auto e){return e.route==route;}),pending.end());
    }
    template<class Send> void drain(double now, Send send) {
        int i=0,n=0,j=0,m=0;
        fifo.prepareToRead(fifo.getNumReady(),i,n,j,m);
        auto collect = [&](int start, int count) {
            for (int k=start; k<start+count; ++k) {
                const auto& e=ring[size_t(k)];
                if (!e.status) clearRoute(e.route,send);
                else if (destinations.count(e.route)) pending.push_back(e);
            }
        };
        collect(i,n); collect(j,m);
        fifo.finishedRead(n+m);
        if (overflow.exchange(false,std::memory_order_acq_rel)) {
            for (const auto& pair:destinations) clearRoute(pair.first,send);
            pending.clear(); return;
        }
        if (pending.empty()) return;
        std::stable_sort(pending.begin(),pending.end(),[](auto a,auto b){return a.time<b.time;});
        auto end=pending.begin();
        for (;end!=pending.end() && end->time<=now;++end) {
            const auto e=*end; const auto dest=destinations.find(e.route);
            if(dest==destinations.end())continue;
            auto output=[&](auto s,auto a,auto b){send(dest->second.id,s,a,b);};
            active[e.route].insert(e.source);
            notes[dest->second.id].message(e.source,jaras::routedMIDIStatus(e.status, dest->second.channel),e.a,e.b,output);
        }
        pending.erase(pending.begin(),end);
    }
private:
    static constexpr int capacity=8192;
    AbstractFifo fifo{capacity};
    std::vector<Message> ring = std::vector<Message>(capacity);
    std::atomic<bool> overflow{false};
    std::vector<Message> pending;
    std::map<Token,std::set<Token>> active;
    std::map<int,jaras::DeviceNoteState> notes;
};
}
