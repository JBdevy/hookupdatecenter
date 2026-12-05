#pragma once
#include "ProjectSync.hpp"
#include <map>
#include <set>

namespace jaras::projectSync {
struct RegionAddress { ID id; std::string name; double start=0,end=0; };
struct Arrangement {
    ID song;
    std::string name;
    std::vector<RegionAddress> regions;
    std::vector<ID> tracks;
    std::vector<RegionAddress> markers;
    std::string playlistName;
    std::vector<ID> entries, entryRegions;
    std::vector<TrackHeight> heights;
    std::vector<RegionTuning> tunings;
};
inline Arrangement describe(const Project& project, const Song& song) {
    Arrangement a; a.song=song.id; a.name=song.name;
    for(const auto& r:song.parts) a.regions.push_back({r.id,r.name,r.startTime,r.endTime});
    for (const auto& part : song.parts) {
        std::optional<int> steps;
        if (part.pitchSemitones) steps = *part.pitchSemitones + 12;
        a.tunings.push_back({part.id, steps, part.pitchTrackIDs, part.pitchGroupIDs});
    }
    for (const auto& t : song.tracks) {
        a.tracks.push_back(t.id);
        a.heights.push_back({t.id, t.heightScale});
    }
    if(song.markers) for(const auto& m:*song.markers) a.markers.push_back({m.id,m.name,m.position,m.position});
    if(project.regionSetlist) for(const auto& list:project.regionSetlist->playlists) {
        if(list.id!=project.regionSetlist->selectedId) continue;
        a.playlistName=list.name;
        for(const auto& entry:list.regionIds) { a.entries.push_back(entry); a.entryRegions.push_back(list.resolvedRegionId(entry)); }
        break;
    }
    return a;
}
template<class A> inline void archiveAddresses(A& io,std::vector<RegionAddress>& entries) {
    std::uint64_t size=entries.size(); io(size);
    if(size>2048) throw std::invalid_argument("Project Sync: too many regions");
    entries.resize(size_t(size));
    for(auto& r:entries) {
        io(r.id);io(r.name);io(r.start);io(r.end);
        if(r.start<0 || r.end<r.start) throw std::invalid_argument("Invalid Project Sync region");
    }
}
inline std::vector<unsigned char> encodeArrangement(Arrangement a) {
    Writer w; std::uint64_t version=2;w(version);w(a.song);w(a.name);archiveAddresses(w,a.regions);w(a.tracks);
    archiveAddresses(w,a.markers);w(a.playlistName);w(a.entries);w(a.entryRegions);
    archiveEdits(w,a.heights,a.tunings);
    if(w.bytes.size()>262144) throw std::invalid_argument("Project Sync arrangement too large");
    return std::move(w.bytes);
}
inline Arrangement decodeArrangement(const void* data,size_t size) {
    if(size>262144) throw std::invalid_argument("Project Sync arrangement too large");
    Reader r{static_cast<const unsigned char*>(data),size};std::uint64_t version;r(version);
    if(version!=1 && version!=2) throw std::invalid_argument("Unsupported Project Sync arrangement");
    Arrangement a;r(a.song);r(a.name);archiveAddresses(r,a.regions);r(a.tracks);
    archiveAddresses(r,a.markers);r(a.playlistName);r(a.entries);r(a.entryRegions);
    if(version >= 2) archiveEdits(r,a.heights,a.tunings);
    if(r.offset!=size || a.entries.size()!=a.entryRegions.size()) throw std::invalid_argument("Invalid Project Sync arrangement");
    return a;
}
using IDMap = std::map<ID,ID>;
inline std::string matchName(const std::string& name) {
    std::string key;
    bool space=false;
    for(unsigned char c:name) {
        if(std::isspace(c)) {space=!key.empty();continue;}
        if(space) key.push_back(' ');
        space=false;
        key.push_back(char(std::tolower(c)));
    }
    return key;
}
inline std::optional<ID> mapped(const IDMap& ids,const std::optional<ID>& id) {
    if(!id) return {};
    auto found=ids.find(*id);
    return found==ids.end()?std::nullopt:std::optional<ID>(found->second);
}
// Prefer the saved UUID. For independently assembled shows match the nth
// occurrence of a name in timeline order, including when IDs match only partly.
inline IDMap matchAddresses(std::vector<RegionAddress> a,std::vector<RegionAddress> b) {
    auto byTime=[](const auto& l,const auto& r){return l.start<r.start;};
    std::stable_sort(a.begin(),a.end(),byTime);std::stable_sort(b.begin(),b.end(),byTime);
    IDMap result;std::set<ID> used;
    std::map<std::string,ID> localIDs;
    for(const auto& r:b) localIDs.emplace(matchName(r.id),r.id);
    for(const auto& r:a) {
        auto found=localIDs.find(matchName(r.id));
        if(found!=localIDs.end()) {result[r.id]=found->second;used.insert(found->second);}
    }
    std::map<std::string,std::vector<ID>> byName;
    for(const auto& r:b) if(!used.count(r.id)) byName[matchName(r.name)].push_back(r.id);
    std::map<std::string,size_t> occurrence;
    for(const auto& r:a) if(!result.count(r.id)) {
        auto key=matchName(r.name);auto it=byName.find(key);
        auto index=occurrence[key]++;
        if(it!=byName.end() && index<it->second.size()) result[r.id]=it->second[index];
    }
    return result;
}
struct MatchedArrangement {
    IDMap regions,tracks,markers,entries;
    std::optional<ID> playlist;
    std::vector<std::string> missing;
    std::vector<TrackHeight> heights;
    std::vector<RegionTuning> tunings;
    struct Span {double start,end,localStart,localEnd;};
    std::vector<Span> spans;
    double position(double seconds) const {
        if(spans.empty()) return seconds;
        const Span* previous=nullptr;
        for(const auto& s:spans) {
            if(s.start>seconds) break;
            if(seconds<s.end && (!previous || previous->start<=s.start)) previous=&s;
            else if(!previous || seconds>=previous->end) previous=&s;
        }
        if(!previous) return std::max(0.,spans.front().localStart+seconds-spans.front().start);
        if(seconds>=previous->end) return std::max(0.,previous->localEnd+(seconds-previous->end));
        return std::clamp(previous->localStart+seconds-previous->start,previous->localStart,previous->localEnd);
    }
    std::optional<ID> focus(std::optional<ID> id) const { auto entry=mapped(entries,id);return entry?entry:mapped(regions,id); }
};
inline MatchedArrangement match(const Arrangement& a,const Project& project,const Song& song) {
    auto local=describe(project,song);
    MatchedArrangement m;m.regions=matchAddresses(a.regions,local.regions);m.markers=matchAddresses(a.markers,local.markers);
    for(size_t i=0;i<std::min(a.tracks.size(),local.tracks.size());++i) m.tracks.emplace(a.tracks[i],local.tracks[i]);
    std::map<ID, const Track*> localTracks;
    for (const auto& t : song.tracks) localTracks[t.id] = &t;
    for (const auto& h : a.heights) {
        auto id = mapped(m.tracks, h.id);
        if (id && localTracks.at(*id)->heightScale != h.scale) m.heights.push_back({*id, h.scale});
    }
    std::map<ID, const Part*> localParts;
    for (const auto& r : song.parts) localParts[r.id] = &r;
    auto mapTargets = [&](const std::optional<std::vector<ID>>& list) -> std::optional<std::vector<ID>> {
        if (!list) return std::nullopt;
        std::vector<ID> result;
        for (const auto& source : *list) {
            auto id = mapped(m.tracks, source);
            if (id && fixedTrackName(localTracks.at(*id)->role).empty()) result.push_back(*id);
        }
        return result;
    };
    for (const auto& t : a.tunings) {
        auto id = mapped(m.regions, t.id);
        if (!id) continue;
        const auto& part = *localParts.at(*id);
        auto tracks = mapTargets(t.tracks), groups = mapTargets(t.groups);
        std::optional<int> localSteps;
        if (part.pitchSemitones) localSteps = *part.pitchSemitones + 12;
        if (t.biasedSteps != localSteps || tracks != part.pitchTrackIDs || groups != part.pitchGroupIDs)
            m.tunings.push_back({*id, t.biasedSteps, std::move(tracks), std::move(groups)});
    }
    std::map<ID,const RegionAddress*> target;
    for(const auto& r:local.regions) target[r.id]=&r;
    for(const auto& r:a.regions) {
        if(auto id=mapped(m.regions,r.id)) {auto t=target.at(*id);m.spans.push_back({r.start,r.end,t->start,t->end});}
        else m.missing.push_back(r.name);
    }
    std::stable_sort(m.spans.begin(),m.spans.end(),[](auto& l,auto& r){return l.start<r.start;});
    if(project.regionSetlist && !a.playlistName.empty()) for(const auto& p:project.regionSetlist->playlists) {
        if(p.songId!=song.id || matchName(p.name)!=matchName(a.playlistName)) continue;
        m.playlist=p.id;
        std::map<ID,std::vector<ID>> rows;
        for(const auto& id:p.regionIds) rows[p.resolvedRegionId(id)].push_back(id);
        std::map<ID,size_t> order;
        for(size_t i=0;i<a.entries.size();++i) if(auto r=mapped(m.regions,a.entryRegions[i])) {
            auto it=rows.find(*r);auto n=order[*r]++;
            if(it!=rows.end() && n<it->second.size()) m.entries[a.entries[i]]=it->second[n];
        }
        break;
    }
    return m;
}
inline void translate(Frame& f,const MatchedArrangement& m,const Project& project,const Song& song,const TransportState& current) {
    f.project=project.projectSyncID.value_or(project.id);
    f.heights=m.heights; f.tunings=m.tunings;
    auto& t=f.transport;
    bool missingPlaying=t.regionId && !mapped(m.regions,t.regionId);
    t.songId=song.id;if(t.queue.songId)t.queue.songId=song.id;
    auto position=[&](double& value){value=m.position(value);};
    auto time=[&](std::optional<double>& value){if(value)position(*value);};
    position(t.position);position(t.editPosition);position(t.subPlay.position);
    time(t.loop.start);time(t.loop.end);time(f.playStart);time(f.subPlayStart);
    time(t.ignoreNextAfter);time(t.ignoreNextEnd);position(t.queueStartedAt);position(t.sectionQueueStartedAt);
    if(t.loop.start && t.loop.end && *t.loop.end<=*t.loop.start) {t.loop.start.reset();t.loop.end.reset();t.loop.enabled=false;}
    for(auto ref:{&t.regionId,&t.queuedRegionId,&t.playbackStartRegionId,&t.subPlaybackStartRegionId,
                  &t.ignoreNextRegionId,&t.exclusivePlaybackRegionId,&t.subExclusivePlaybackRegionId,&f.automaticSubplayQueue})
        *ref=mapped(m.regions,*ref);
    t.queuedSectionMarkerId=mapped(m.markers,t.queuedSectionMarkerId);t.automaticSectionTriggerId=mapped(m.markers,t.automaticSectionTriggerId);
    t.playlistEntryId=mapped(m.entries,t.playlistEntryId);t.queuedPlaylistEntryId=mapped(m.entries,t.queuedPlaylistEntryId);
    if(t.multiLoop) {
        auto& loop=*t.multiLoop;position(loop.start);position(loop.end);position(loop.releasePosition);
        auto& tracks=loop.config.tracks;
        tracks.erase(std::remove_if(tracks.begin(),tracks.end(),[&](auto& track){
            if(track.id=="master" || track.id=="00000000-0000-0000-0000-000000000000") return false;
            auto id=mapped(m.tracks,track.id);if(!id)return true;track.id=*id;return false;
        }),tracks.end());
        if(loop.end<=loop.start)t.multiLoop.reset();
    }
    if(missingPlaying) {
        t.playing=false;t.subPlay.playing=false;t.paused=false;t.position=current.position;t.editPosition=current.editPosition;t.multiLoop.reset();
    }
    auto mapList=[](std::optional<std::vector<ID>>& list,const IDMap& ids) {
        if(!list)return;
        std::vector<ID> mappedList;
        for(const auto& entry:*list)if(auto id=mapped(ids,entry)) mappedList.push_back(*id);
        list=std::move(mappedList);
    };
    if(f.setlist) { f.setlist->selectedId=m.playlist;mapList(f.setlist->playedLiveRegionIDs,m.regions);mapList(f.setlist->subplayExclusiveTrackIDs,m.tracks); }
    auto& tracks=f.mixer.tracks;
    tracks.erase(std::remove_if(tracks.begin(),tracks.end(),[&](auto& track){
        auto id=mapped(m.tracks,track.id);if(!id)return true;track.id=*id;return false;
    }),tracks.end());
}
} // namespace jaras::projectSync
