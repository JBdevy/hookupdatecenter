#pragma once
#include "ProjectionSelection.h"
#include "ItemTextColors.h"
#include "RegionPitch.h"
#include "Session.h"
#include "StageState.h"
namespace catlive {
struct StageContent {
    var payload = object();
    File media;
    Image noticeImage;
    static StageContent make(const Session &session, const StageState &stage, int index, bool imageOnly = false) {
        StageContent result;
        auto &out=result.payload;
        const auto settings=stage.settings(index);
        const auto transport=session.presentationTransport();
        const double position=(transport.playing||transport.paused)?transport.position:transport.editPosition;
        const bool preview=stage.preview && flag(settings,"previewEnabled",true) && !flag(settings,"ignorePreview");
        put(out,"index",index);put(out,"settings",settings);put(out,"preview",preview);
        put(out,"loopActive",transport.loop.enabled);
        put(out,"loopLabel",localization::translate("Loop ativo"));
        put(out,"timer",stage.timeText(true));put(out,"expired",stage.expired());
        put(out,"localTime",Time::getCurrentTime().formatted("%H:%M:%S"));
        put(out,"mediaStretch",flag(settings,"mediaStretch"));
        const auto noticeSettings=stage.preferences.value("jaras.notices.appearance",object());
        const bool activeNotice=!preview && stage.noticeActive() && flag(noticeSettings,index==1?"window1":"window2",true);
        auto notice=object();put(notice,"active",activeNotice);
        if(activeNotice) {
            put(notice,"id",String(stage.noticeSent,6));
            put(notice,"message",stage.noticeText(noticeSettings));
            put(notice,"font",str(noticeSettings,"font","Arial"));
            put(notice,"scale",num(noticeSettings,"scale",100));
            put(notice,"textColor",(int)(StageState::colour(noticeSettings,"text",0xffffff).getARGB()&0xffffff));
            put(notice,"backgroundColor",(int)(StageState::colour(noticeSettings,"background",0).getARGB()&0xffffff));
            put(notice,"flashColor",(int)(StageState::colour(noticeSettings,"flash",0xffdc52).getARGB()&0xffffff));
            put(notice,"elapsed",std::max(0.,StageState::now()-stage.noticeSent));
            if(stage.noticeImage.isValid()) { result.noticeImage=stage.noticeImage;put(notice,"imageID",String(stage.noticeSent,6)); }
        }
        put(out,"notice",notice);
        String name,queued,lyrics,chords;double progress=0;
        Array<var> blocks;
        if(const auto *song=session.song()) {
            const jaras::Part *current=nullptr;
            for(const auto &part:song->parts) {
                if(position>=part.startTime && position<part.endTime && (!current || part.endTime-part.startTime<current->endTime-current->startTime)) current=&part;
                if(transport.queuedRegionId==part.id)queued=text(part.name);
            }
            if(current)name=text(current->name);
            if(queued.isEmpty())for(const auto &entry:session.project().songs)if(entry.id==transport.queue.songId)queued=text(entry.name);
            const jaras::AudioClip *lyric=nullptr,*chord=nullptr,*media=nullptr;
            const jaras::Track *lyricTrack = nullptr;
            const double mediaPosition=transport.playing||transport.paused?transport.position:transport.editPosition;
            for(const auto &track:song->tracks) if(!track.mute) {
                const bool target=track.role.id==(index==2?"teleprompt2":"teleprompt");
                if (!target && track.role.id!="chords") continue;
                const jaras::AudioClip *active=nullptr;
                for(const auto &clip:track.clips) if(!clip.muted) {
                    const bool projection=projectionMedia(clip);
                    if (target && projection && !media && mediaPosition >= clip.startTime && mediaPosition < clip.startTime + clip.duration) {
                        static const StringArray imageExtensions{"png", "jpg", "jpeg", "gif", "bmp", "webp", "heic"};
                        const auto extension = text(projectionPath(clip)).fromLastOccurrenceOf(".", false, false);
                        if (!imageOnly || imageExtensions.contains(extension, true)) media = &clip;
                    }
                    if(!projection && clip.text && position>=clip.startTime && position<clip.startTime+clip.duration && (!active||clip.startTime>active->startTime))active=&clip;
                }
                if (target && !lyric && active) { lyric = active; lyricTrack = &track; }
                if(track.role.id=="chords" && !chord)chord=active;
            }
            const auto *pitchRegion = transport.playing ? regionPitch::target(*song, transport) : regionPitch::at(*song, position);
            const int semitones = pitchRegion ? pitchRegion->pitchSemitones.value_or(0) : 0;
            const bool uppercase = str(settings, "textCase") == "uppercase";
            const size_t captionIndex = index == 1 ? 0 : 1;
            lyrics = stage.lyricCaptions[captionIndex].update(lyric ? text(*lyric->text) : String{}, semitones, uppercase);
            chords = stage.chordCaptions[captionIndex].update(chord ? text(*chord->text) : String{}, semitones, uppercase);
            if (lyric && lyricTrack && lyric->duration > 0 && (imageOnly || str(settings, "lyricsDisplayMode") == "verticalScroll")) {
                auto scroll = object();
                const double elapsed = jlimit(0., lyric->duration, position - lyric->startTime);
                put(scroll, "id", text(lyric->id));
                put(scroll, "elapsed", elapsed);
                put(scroll, "duration", lyric->duration);
                put(scroll, "playing", transport.playing);
                const jaras::AudioClip *upcoming = nullptr;
                for (const auto &clip : lyricTrack->clips) {
                    if (clip.startTime > lyric->startTime && clip.duration > 0 && !clip.muted && clip.text &&
                        !clip.text->empty() && !projectionMedia(clip) && (!upcoming || clip.startTime < upcoming->startTime))
                        upcoming = &clip;
                }
                if (upcoming) {
                    const auto nextText = ItemTextColors::renderChords(text(*upcoming->text), semitones, uppercase);
                    if (nextText.getNumBytesAsUTF8() <= 65536) put(scroll, "nextText", nextText);
                }
                if (elapsed < std::min(.24, lyric->duration * .30)) {
                    const jaras::AudioClip *previous = nullptr;
                    for (const auto &clip : lyricTrack->clips) {
                        if (!clip.muted && clip.text && !clip.text->empty() && !projectionMedia(clip) &&
                            clip.startTime < lyric->startTime && clip.startTime + clip.duration >= lyric->startTime - .001 &&
                            (!previous || clip.startTime > previous->startTime)) previous = &clip;
                    }
                    if (previous) put(scroll, "previousText", ItemTextColors::renderChords(text(*previous->text), semitones, uppercase));
                }
                put(out, "lyricScroll", scroll);
            }
            const auto *progressClip=str(settings,"progressMode")=="chords"?chord:lyric;
            if(progressClip && progressClip->duration>0 && flag(settings,"progressEnabled"))
                progress=std::round(jlimit(0.,1.,(position-progressClip->startTime)/progressClip->duration)*1000)/1000;
            if(media && !preview) {
                result.media=ProjectCodec::mediaInput(session.mediaDirectory,projectionPath(*media));
                put(out,"mediaID",text(media->id));put(out,"imageID",text(media->id));put(out,"mediaName",text(media->name));
                put(out,"mediaKind",result.media.hasFileExtension("png;jpg;jpeg;gif;bmp;webp;heic")?"image":"video");
                put(out,"mediaTime",std::max(0.,projectionClock(*media,mediaPosition).first));
                put(out,"mediaRate",transport.playing?projectionClock(*media,mediaPosition).second:0);
            }
            std::vector<std::pair<ID,const jaras::Part*>> roots;
            const auto &setlist=session.project().regionSetlist;
            const jaras::RegionPlaylist *playlist=nullptr;
            if(setlist)for(const auto &entry:setlist->playlists)if(entry.id==setlist->selectedId && entry.songId==song->id)playlist=&entry;
            if(playlist) {for(const auto &id:playlist->regionIds)for(const auto &part:song->parts)if(part.id==playlist->resolvedRegionId(id))roots.push_back({id,&part});}
            if(!playlist){for(const auto &part:song->parts)if(!part.parentRegionID)roots.push_back({part.id,&part});
                const int order = stage.previewFollow ? (int)stage.preferences.value("jaras.setlist.allRegionsOrder", 0) : 0;
                std::stable_sort(roots.begin(),roots.end(),[order](auto a,auto b){return StageState::setlistBefore(*a.second,*b.second,order);});}
            struct PreviewRegion { ID first; const jaras::Part *second; ID playlistEntry; std::vector<ID> anchors; };
            std::vector<PreviewRegion> regions;
            std::map<ID,std::vector<const jaras::Part*>> drawerChildren;
            for(const auto &part:song->parts)if(part.parentRegionID)drawerChildren[*part.parentRegionID].push_back(&part);
            for(auto &family:drawerChildren)std::stable_sort(family.second.begin(),family.second.end(),[](auto a,auto b){return a->startTime<b->startTime;});
            const auto childID=[](ID child,const ID &parent,const ID &occurrence){
                if(parent==occurrence)return child;
                const auto compact=[](const ID &value){ID result;for(char c:value)if(c!='-')result+=c>='a'&&c<='f'?char(c-'a'+'A'):c;return result;};
                const auto c=compact(child),p=compact(parent),o=compact(occurrence);
                const auto valid=[](const ID &v){return v.size()==32&&std::all_of(v.begin(),v.end(),[](char x){return (x>='0'&&x<='9')||(x>='A'&&x<='F');});};
                if(!valid(c)||!valid(p)||!valid(o))return child;
                const auto nibble=[](char x){return x<='9'?x-'0':x-'A'+10;};
                ID result;
                for(size_t i=0;i<32;++i){
                    if(i==8||i==12||i==16||i==20)result+='-';
                    result+="0123456789ABCDEF"[nibble(c[i])^nibble(p[i])^nibble(o[i])];
                }
                return result;
            };
            std::function<void(const jaras::Part*,ID,ID,std::vector<ID>,std::set<ID>)> appendSongs;
            appendSongs=[&](const jaras::Part *part,ID entry,ID root,std::vector<ID> anchors,std::set<ID> visited){
                if(!visited.insert(part->id).second)return;
                const auto nested=drawerChildren.find(part->id);
                if(nested==drawerChildren.end()){regions.push_back({entry,part,root,std::move(anchors)});return;}
                bool first=true;
                for(const auto *child:nested->second){
                    auto childAnchors=first?anchors:std::vector<ID>{};childAnchors.push_back(child->id);
                    appendSongs(child,childID(child->id,part->id,entry),root,std::move(childAnchors),visited);first=false;
                }
            };
            for(const auto &root:roots)appendSongs(root.second,root.first,root.first,{root.first},{});
            auto block=[&](ID id,String label,unsigned colour){auto v=object();put(v,"id",text(id));put(v,"name",label);put(v,"nameColor",(int)(stage.preferences.colour("jaras.setlist.blockTextColor",0x69ed91).getARGB()&0xffffff));put(v,"color",(int64)colour);put(v,"duration",0.);put(v,"songs",Array<var>{});put(v,"rows",Array<var>{});return v;};
            const bool followsSetlistColor = playlist && (bool)stage.preferences.value("jaras.setlist.followBlockColor", false);
            Array<var> all;all.add(block(song->id,"",0xffea00));
            auto appendBlocks=[&](std::optional<ID> before){if(setlist&&setlist->blocks)for(const auto &b:*setlist->blocks)
                if(b.songId==song->id&&b.playlistId==(playlist?std::optional<ID>(playlist->id):std::nullopt)&&b.beforeRegionId==before)all.add(block(b.id,text(b.name),b.color));};
            std::set<ID> played;
            if(setlist && setlist->liveEnabled.value_or(false) && setlist->playedLiveRegionIDs)
                played.insert(setlist->playedLiveRegionIDs->begin(),setlist->playedLiveRegionIDs->end());
            // The wrapper represents all current children, just like the setlist.
            std::map<ID,std::vector<ID>> children;
            for(const auto &part:song->parts)if(part.parentRegionID)children[*part.parentRegionID].push_back(part.id);
            for(const auto &family:children){
                played.erase(family.first);
                if(std::all_of(family.second.begin(),family.second.end(),[&](const auto &id){return played.count(id)>0;}))played.insert(family.first);
            }
            std::optional<ID> playingEntry,queuedEntry,queuedOwner;
            for(const auto &entry:regions){
                if(entry.second==current&&(!playingEntry||transport.playlistEntryId==entry.playlistEntry))playingEntry=entry.first;
                if(transport.queuedRegionId&&(transport.queuedRegionId==entry.second->id||transport.queuedRegionId==entry.second->parentRegionID)&&
                    (!queuedEntry||(transport.queuedPlaylistEntryId==entry.playlistEntry&&queuedOwner!=entry.playlistEntry))){
                    queuedEntry=entry.first;queuedOwner=entry.playlistEntry;
                }
            }
            const auto *owner=current;
            for(const auto &part:song->parts)if(transport.regionId==part.id)owner=&part;
            const double playbackEnd=transport.ignoreNextEnd.value_or(owner?owner->endTime:song->duration);
            const double queueProgress=jlimit(0.,1.,(playbackEnd-transport.position)/std::max(.001,playbackEnd-transport.queueStartedAt));
            const bool scrollsWithSetlist = stage.previewFollow && !playlist;
            const auto top = scrollsWithSetlist && stage.previewFirstRegion ? stage.previewFirstRegion() : std::optional<ID>{};
            auto firstRow = top ? std::find_if(regions.begin(), regions.end(), [&](const auto &entry) {
                return entry.first == *top || entry.playlistEntry == *top;
            }) : regions.begin();
            if (firstRow == regions.end()) firstRow = regions.begin();
            const auto focus = session.focusedRegion ? session.focusedRegion : transport.playlistEntryId ? transport.playlistEntryId : transport.regionId;
            String selectedBlock;
            for(auto it=firstRow; it!=regions.end(); ++it){
                const auto &entry=*it;
                const auto *part=entry.second;
                if (!scrollsWithSetlist) for (const auto &anchor : entry.anchors) appendBlocks(anchor);
                auto &b=all.getReference(all.size()-1);auto rows=list(get(b,"songs"));auto row=object();
                if (selectedBlock.isEmpty() && (entry.first == focus || entry.playlistEntry == focus)) selectedBlock = str(b,"id");
                const auto duration=part->endTime-part->startTime;
                put(row,"id",text(entry.first));
                put(row,"name",part->uppercaseName.value_or(true)?unicodeCase(text(part->name)):text(part->name));
                put(row,"duration",duration);
                const bool active=(transport.playing||transport.paused)&&playingEntry==entry.first;
                const bool waiting=(transport.playing||transport.paused)&&queuedEntry==entry.first;
                put(row,"liveExecuted",played.count(part->id)>0);put(row,"playing",active);put(row,"queued",waiting);
                const double regionEnd=transport.ignoreNextEnd.value_or(part->endTime);
                put(row,"playbackProgress",active?jlimit(0.,1.,(transport.position-part->startTime)/std::max(.001,regionEnd-part->startTime)):waiting?queueProgress:0.);
                const auto mode = str(settings, "previewRegionColorSource", "region");
                auto regionColor = part->color.value_or((unsigned)(int64)get(b,"color"));
                if (followsSetlistColor || mode == "setlist")
                    regionColor = stage.preferences.setlistColour(playlist != nullptr, part->parentRegionID.has_value()).getARGB() & 0xffffffu;
                else if (mode == "user")
                    regionColor = StageState::colour(settings,"previewRegionColor",0xffffff).getARGB() & 0xffffffu;
                if (followsSetlistColor) {
                    if (!part->parentRegionID && all.size() > 1) regionColor = (unsigned)(int64)get(b, "color");
                    put(row, "followsSetlistColor", true);
                    put(row, "color", (int64)regionColor);
                } else {
                    put(row,"color",(playingEntry==entry.first)?get(settings,"highlightColor",0x00ff55):(queuedEntry==entry.first)?get(settings,"queueNameColor",0xffea00):var((int64)regionColor));
                }
                rows.add(row);put(b,"songs",rows);put(b,"rows",rows);put(b,"duration",num(b,"duration")+duration);
            }
            if (!scrollsWithSetlist) appendBlocks({});
            Array<var> nonempty;
            for(const auto &b:all)if(str(b,"name").isNotEmpty()||!list(get(b,"songs")).isEmpty())nonempty.add(b);
            if (scrollsWithSetlist && !nonempty.isEmpty()) {
                auto flat = nonempty[0];
                put(flat,"scrollsWithSetlist",true);
                blocks.add(flat);
            } else if (stage.previewFollow && !nonempty.isEmpty()) {
                int current = 0;
                for (int i=0; i<nonempty.size(); ++i) if (str(nonempty[i],"id")==selectedBlock) { current=i; break; }
                const int first = stage.previewFollow == 1 ? std::max(0,current-1) : current;
                const int last = stage.previewFollow == 2 ? std::min(nonempty.size()-1,current+1) : current;
                for (int i=first; i<=last; ++i) blocks.add(nonempty[i]);
            } else {
                const auto [first, count] = stage.previewBlocks(stage.previewPage);
                for (int i=first; i<std::min(nonempty.size(),first+count); ++i) blocks.add(nonempty[i]);
            }
        }
        put(out,"text",ItemTextColors::plain(lyrics));put(out,"chords",ItemTextColors::plain(chords));put(out,"textStyled",lyrics);put(out,"chordsStyled",chords);put(out,"song",name);put(out,"queued",queued);put(out,"progress",progress);put(out,"blocks",blocks);
        return result;
    }
};
}
