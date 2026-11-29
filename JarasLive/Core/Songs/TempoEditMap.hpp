#pragma once
#include "Song.hpp"
#include "TempoPlaybackRate.hpp"
#include <algorithm>
#include <cmath>
#include <set>
#include <unordered_map>
#include "../Audio/PiecewiseTimeMap.hpp"
#include "../Tracks/AutomationTiming.hpp"
namespace jaras {
// Keep in step with TimelineTempo.swift. Detection batches intentionally bypass
// this edit map: inserting a measured tempo must not move the source material.
class TempoEditMap {
    struct Span { double start, end, output, scale; };
    std::vector<Span> spans;
    std::unordered_map<ID,double> clipStarts,clipDurations,regionDurations,markerStarts;
    std::unordered_map<ID,ID> tempoEndRegions;
    static bool folder(const Song& song,const Part& part) {
        return std::any_of(song.parts.begin(),song.parts.end(),[&](const auto& child){return child.parentRegionID==part.id;});
    }
    static double ownershipEnd(const Song& song,const Part& part) {
        if(part.parentRegionID) for(const auto& group:song.parts) if(group.id==*part.parentRegionID) return group.endTime;
        return part.endTime;
    }
    static const Part* owner(const Song& song,double time) {
        const Part* result=nullptr;
        for(const auto& part:song.parts) if(!folder(song,part) && part.startTime<=time && time<ownershipEnd(song,part) &&
            (!result || part.startTime>result->startTime || (part.startTime==result->startTime && part.id>result->id))) result=&part;
        return result;
    }
    static const Part* owner(const Song& song,const AudioClip& clip) {
        if(clip.regionOwnerID) {
            const auto found=std::find_if(song.parts.begin(),song.parts.end(),[&](const auto& part){return part.id==*clip.regionOwnerID;});
            if(found==song.parts.end()) return nullptr;
            if(!folder(song,*found)) return &*found;
            // Importers may assign a crossing item to its unified parent.
            // Resolve its child once from the onset, never from the tail.
            const Part* result=nullptr;
            for(const auto& child:song.parts) if(child.parentRegionID==found->id && child.startTime<=clip.startTime &&
                (!result || child.startTime>result->startTime || (child.startTime==result->startTime && child.id>result->id))) result=&child;
            return result?result:&*found;
        }
        return song.regionOwnershipInitialized?nullptr:owner(song,clip.startTime);
    }
    static double ownerLimit(const Song& song,const Part& part) {
        double end=ownershipEnd(song,part);
        for(const auto& next:song.parts) if(!folder(song,next) && next.startTime>part.startTime &&
            (!part.parentRegionID || next.parentRegionID==part.parentRegionID)) end=std::min(end,next.startTime);
        return end;
    }
    static double rate(const Song& song, double time, const Part* part=nullptr) {
        const double limit=part?ownerLimit(song,*part):0;
        if(!part) { const auto* marker=tempoPlayback::active(song,time);return marker?tempoPlayback::rate(song,*marker):1.; }
        const TimelineMarker* active=nullptr;
        if(song.markers) for(const auto& marker:*song.markers)
            if(marker.tempoBPM && (!part || (marker.position>=part->startTime && marker.position<limit &&
                (!marker.regionOwnerID || marker.regionOwnerID==part->id || marker.regionOwnerID==part->parentRegionID))) &&
                marker.position<=time && (!active || marker.position>active->position || (marker.position==active->position && marker.id>active->id))) active=&marker;
        if(!active) return 1;
        return tempoPlayback::rate(song,*active);
    }
    struct RatePoint { double time, speed; ID markerID; };
    using Program = std::vector<RatePoint>;
    static Program program(const Song& song, const Part* part=nullptr) {
        if(!part) {
            struct MarkerRange { const TimelineMarker* marker; double end; };
            std::vector<MarkerRange> ranges;
            std::vector<double> times;
            if(song.markers)for(const auto& marker:*song.markers)if(marker.tempoBPM) {
                const auto end=tempoPlayback::markerEnd(song,marker);
                ranges.push_back({&marker,end});
                times.push_back(marker.position);
                if(std::isfinite(end))times.push_back(end);
            }
            std::sort(times.begin(),times.end());times.erase(std::unique(times.begin(),times.end()),times.end());
            Program result;
            for(const auto time:times) {
                const TimelineMarker* active=nullptr;
                for(const auto& [marker,end]:ranges)
                    if(marker->position<=time && time<end &&
                       (!active || marker->position>active->position ||
                        (marker->position==active->position && marker->id>active->id))) active=marker;
                result.push_back({time,active?tempoPlayback::rate(song,*active):1.,active?active->id:ID{}});
            }
            return result;
        }
        if (const auto* anchor = tempoPlayback::regionAnchor(song, part->id))
            return {{0, *anchor->tempoPlaybackRate, anchor->id}};
        const double limit=ownerLimit(song,*part);
        std::vector<const TimelineMarker*> markers;
        if(song.markers) for(const auto& marker:*song.markers)
            if(marker.tempoBPM && (!part || (marker.position>=part->startTime && marker.position<limit &&
                (!marker.regionOwnerID || marker.regionOwnerID==part->id || marker.regionOwnerID==part->parentRegionID)))) markers.push_back(&marker);
        std::sort(markers.begin(),markers.end(),[](auto a,auto b){return a->position==b->position?a->id<b->id:a->position<b->position;});
        Program result;
        for(auto marker:markers) {
            const double speed=tempoPlayback::rate(song,*marker);
            if(!result.empty() && result.back().time==marker->position) result.back()={marker->position,speed,marker->id};
            else result.push_back({marker->position,speed,marker->id});
        }
        return result;
    }
    static double itemReference(const AudioClip& clip,const Program& program,double time) {
        if(clip.tempoRateReferences.empty())return 1.;
        // New markers inherit the preceding known reference. A reset remains
        // valid when tempo sections are inserted or removed later.
        double result=1.;
        for(const auto& point:program) {
            if(point.time>time)break;
            if(point.markerID.empty()){result=1.;continue;}
            for(const auto& reference:clip.tempoRateReferences)if(reference.markerID==point.markerID){result=reference.rate;break;}
        }
        return result;
    }
    static double speedAt(const Program& program, double time) {
        auto found=std::upper_bound(program.begin(),program.end(),time,[](double at,const auto& point){return at<point.time;});
        return found==program.begin()?1:std::prev(found)->speed;
    }

public:
    // A tempo/pitch gesture and a grid repaint share each owner's compiled
    // tempo program across its stems, rather than rescanning all songs per bin.
    class PlaybackRates {
        Song song;
        std::unordered_map<ID, const Part*> owners;
        std::unordered_map<ID, Program> programs;
    public:
        explicit PlaybackRates(const Song& value) {
            song.bpm=value.bpm; song.timeSettings=value.timeSettings;
            song.regionOwnershipInitialized=value.regionOwnershipInitialized;
            song.parts=value.parts; song.markers=value.markers;
        }
        const Program& points(const AudioClip& clip) {
            auto found=owners.find(clip.id);
            if(found==owners.end()) found=owners.emplace(clip.id, owner(song,clip)).first;
            const auto* part=found->second;
            const auto key=part?part->id:ID{};
            auto cached=programs.find(key);
            if(cached==programs.end())cached=programs.emplace(key,program(song,part)).first;
            return cached->second;
        }
        double playbackRate(const AudioClip& clip,double time) {
            if(clip.frozenMIDI.value_or(false)||clip.renderedTiming.value_or(false)||clip.renderedTempo.value_or(false))return clip.playbackRate;
            const auto& program=points(clip);
            return clip.playbackRate*speedAt(program,time)/itemReference(clip,program,time);
        }
        void preserveImportedRate(AudioClip& clip) {
            if ((!clip.audioFile && !clip.midi) || !clip.tempoRateReferences.empty()) return;
            const auto& program = points(clip);
            if (program.empty()) return;
            const double end = clip.startTime + clip.duration;
            auto first = std::upper_bound(program.begin(), program.end(), clip.startTime,
                [](double time, const auto& point) { return time < point.time; });
            if (first != program.begin()) --first;
            std::set<ID> referenced;
            for (auto point = first; point != program.end() && point->time < end; ++point)
                if (!point->markerID.empty() && referenced.insert(point->markerID).second)
                    clip.tempoRateReferences.push_back({point->markerID, point->speed});
        }
    };
    static const Part* tempoOwner(const Song& song, const AudioClip& clip) { return owner(song, clip); }
    static double tempoEditEnd(const Song& song, const Part& part) {
        return folder(song,part) ? part.endTime : std::min(part.endTime,ownerLimit(song,part));
    }
    // Playback and editor cursors use the same persisted ownership and tempo
    // reference as tempo edits, including tails inside a following song.
    static double playbackRate(const Song& song, const AudioClip& clip, double time) {
        if (clip.frozenMIDI.value_or(false) || clip.renderedTiming.value_or(false) ||
            clip.renderedTempo.value_or(false)) return clip.playbackRate;
        const auto points=program(song,owner(song,clip));
        return clip.playbackRate * speedAt(points,time)/itemReference(clip,points,time);
    }
    TempoEditMap(const Song& before,const Song& after) {
        // Match the Swift map: a unified region's restoring tempo follows its
        // owned tail, not a global mapping that can drift inside that tail.
        if(after.markers) for(const auto& marker:*after.markers) if(marker.tempoBPM && !marker.regionOwnerID) {
            if(std::any_of(before.parts.begin(),before.parts.end(),[&](const auto& part){return std::abs(part.startTime-marker.position)<.000001;})) continue;
            for(const auto& part:before.parts) if(std::abs(part.endTime-marker.position)<.000001 && folder(before,part)) {
                tempoEndRegions[marker.id]=part.id;break;
            }
        }
        std::vector<std::pair<double,double>> occupied;
        for(const auto& part:before.parts) if(!folder(before,part)) occupied.emplace_back(part.startTime,part.endTime);
        for(const auto& track:before.tracks)
            for(const auto& clip:track.clips) if((clip.midi || clip.audioFile || track.audioFile || track.role.id=="timecode" || track.role.id=="generatedClick") && !owner(before,clip)) occupied.emplace_back(clip.startTime,clip.startTime+clip.duration);
        std::sort(occupied.begin(),occupied.end());
        std::vector<std::pair<double,double>> merged;
        for(const auto& interval:occupied) if(interval.second>interval.first) {
            if(!merged.empty() && merged.back().second>=interval.first) merged.back().second=std::max(merged.back().second,interval.second);
            else merged.push_back(interval);
        }
        occupied=std::move(merged);
        std::vector<double> points{0,before.duration,after.duration};
        for(const Song* song:{&before,&after})for(const auto& part:song->parts) {points.push_back(part.startTime);points.push_back(part.endTime);}
        for(const auto& interval:occupied) {points.push_back(interval.first);points.push_back(interval.second);}
        for(const Song* song:{&before,&after}) if(song->markers) for(const auto& marker:*song->markers) if(marker.tempoBPM) points.push_back(marker.position);
        points.erase(std::remove_if(points.begin(),points.end(),[](double p){return !std::isfinite(p)||p<0;}),points.end());
        std::sort(points.begin(),points.end()); points.erase(std::unique(points.begin(),points.end()),points.end());
        const auto oldGlobal=program(before),newGlobal=program(after);
        double output=0;
        for(size_t i=1;i<points.size();++i) {
            const double start=points[i-1],end=points[i],middle=start+(end-start)/2;
            const bool filled=std::any_of(occupied.begin(),occupied.end(),[&](const auto& interval){return interval.first<=middle && middle<interval.second;});
            const double scale=filled ? speedAt(oldGlobal,middle)/speedAt(newGlobal,middle) : 1;
            spans.push_back({start,end,output,scale}); output+=(end-start)*scale;
        }
        // Compile each owner's tempo program once for the whole edit. Looking
        // up ownership and scanning every marker per stem/interval stalls UI.
        std::unordered_map<ID,std::pair<Program,Program>> programs;
        auto resizedDuration=[&](double start,double end,const Part& part) {
            const bool reversed=end<start;
            if(reversed) std::swap(start,end);
            auto cached=programs.find(part.id);
            if(cached==programs.end()) {
                const auto found=std::find_if(after.parts.begin(),after.parts.end(),[&](const auto& value){return value.id==part.id;});
                cached=programs.emplace(part.id,std::make_pair(program(before,&part),program(after,found==after.parts.end()?&part:&*found))).first;
            }
            const auto& oldProgram=cached->second.first;
            const auto& newProgram=cached->second.second;
            std::vector<double> edges{start,end};
            for(const auto* program:{&oldProgram,&newProgram}) for(const auto& point:*program)
                if(point.time>start && point.time<end) edges.push_back(point.time);
            std::sort(edges.begin(),edges.end());edges.erase(std::unique(edges.begin(),edges.end()),edges.end());
            double duration=0;
            for(size_t i=1;i<edges.size();++i) {
                const double middle=edges[i-1]+(edges[i]-edges[i-1])/2;
                duration+=(edges[i]-edges[i-1])*speedAt(oldProgram,middle)/speedAt(newProgram,middle);
            }
            return reversed?-duration:duration;
        };
        if(after.markers) for(const auto& marker:*after.markers) if(marker.regionOwnerID) {
            const auto owner=std::find_if(before.parts.begin(),before.parts.end(),[&](const auto& part){return part.id==*marker.regionOwnerID;});
            if(owner!=before.parts.end() && !folder(before,*owner))
                markerStarts[marker.id]=position(owner->startTime)+resizedDuration(owner->startTime,marker.position,*owner);
        }
        for(const auto& part:before.parts) if(!folder(before,part)) regionDurations[part.id]=resizedDuration(part.startTime,part.endTime,part);
        for(const auto& track:before.tracks) for(const auto& clip:track.clips)
            if(const auto* part=owner(before,clip)) {
                clipStarts[clip.id]=position(part->startTime)+resizedDuration(part->startTime,clip.startTime,*part);
                clipDurations[clip.id]=resizedDuration(clip.startTime,clip.startTime+clip.duration,*part);
            }
    }
    bool changesTime() const {return std::any_of(spans.begin(),spans.end(),[](const auto& span){return std::abs(span.scale-1)>1e-12;});}
    catlive::audio::PiecewiseTimeMap positionMap() const {
        catlive::audio::PiecewiseTimeMap result;
        for(const auto& span:spans)result.append(span.start,span.output,span.scale);
        if(!spans.empty()) {
            const auto& last=spans.back();
            result.append(last.end,last.output+(last.end-last.start)*last.scale,1.);
        }
        return result;
    }
    double position(double time) const {
        if(spans.empty() || !std::isfinite(time) || time<0) return time;
        auto span=std::upper_bound(spans.begin(),spans.end(),time,[](double time,const Span& span){return time<span.end;});
        if(span==spans.end()) {const auto& last=spans.back();return last.output+(last.end-last.start)*last.scale+time-last.end;}
        return span->output+(time-span->start)*span->scale;
    }
    void apply(Song& song) const {
        if(!changesTime()) return;
        for(auto& track:song.tracks) {
            // Automation always follows timing changes, including projects
            // saved with the old optional preference disabled.
            automationTiming::map(track.automationJSON, [&](double time){return position(time);});
            for(auto& marker:track.programChanges) marker.position=position(marker.position);
        }
        for(auto& track:song.tracks) for(auto& clip:track.clips) {
            const double previousDuration=clip.duration;
            const double start=position(clip.startTime),end=position(clip.startTime+clip.duration);
            const auto onset=clipStarts.find(clip.id);clip.startTime=onset==clipStarts.end()?start:onset->second;
            const auto duration=clipDurations.find(clip.id);clip.duration=duration==clipDurations.end()?end-start:duration->second;
            // Printed audio already contains its old tempo map. Apply only this
            // edit's relative change; replaying the marker/reference ratio would
            // stretch the baked audio twice, while ignoring it truncates the tail.
            if((clip.renderedTempo.value_or(false) || clip.renderedTiming.value_or(false) ||
                clip.frozenMIDI.value_or(false)) && previousDuration>0 && clip.duration>0 &&
                std::abs(previousDuration-clip.duration)>1e-12) {
                if(!clip.tempoBasePlaybackRate) clip.tempoBasePlaybackRate=clip.playbackRate;
                clip.playbackRate*=previousDuration/clip.duration;
            }
        }
        for(auto& part:song.parts) {
            part.startTime=position(part.startTime);const auto duration=regionDurations.find(part.id);
            part.endTime=duration==regionDurations.end()?position(part.endTime):part.startTime+duration->second;
        }
        for(auto& part:song.parts) if(folder(song,part)) {
            double end=part.startTime;
            for(const auto& child:song.parts) if(child.parentRegionID==part.id) end=std::max(end,child.endTime);
            part.endTime=end;
        }
        for(auto& track:song.tracks)if(track.role.id=="timecode" && !track.importedTimecodeItems)for(auto& clip:track.clips)if(!clip.audioFile)
            for(const auto& part:song.parts) {
                auto id=part.id;
                if(id.size()==36){const auto digit=std::stoi(id.substr(0,1),nullptr,16)^8;id[0]="0123456789ABCDEF"[digit];}else id+="-timecode";
                if(id==clip.id){clip.timecodeStartOffset=clip.startTime-part.startTime;clip.timecodeEndOffset=clip.startTime+clip.duration-part.endTime;break;}
            }
        if(song.markers) for(auto& marker:*song.markers) {
            const auto anchor=tempoEndRegions.find(marker.id);
            const auto region=anchor==tempoEndRegions.end()?song.parts.end():std::find_if(song.parts.begin(),song.parts.end(),[&](const auto& part){return part.id==anchor->second;});
            const auto onset=markerStarts.find(marker.id);
            marker.position=region!=song.parts.end()?region->endTime:onset!=markerStarts.end()?onset->second:position(marker.position);
        }
        song.duration=position(song.duration);
        for(const auto& track:song.tracks) for(const auto& clip:track.clips) song.duration=std::max(song.duration,clip.startTime+clip.duration);
        for(const auto& part:song.parts) song.duration=std::max(song.duration,part.endTime);
    }
};
}
