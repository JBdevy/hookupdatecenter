#pragma once
#include "Common.h"
#include "ClipTempo.h"
#include "../../Core/Tracks/ItemFade.hpp"
namespace catlive {
inline constexpr float timelineItemVerticalInset = 1.f;

inline void drawMixerKnob(Graphics &g, juce::Point<float> center, float radius, double position, bool pan) {
    auto circle = juce::Rectangle<float>(2 * radius, 2 * radius).withCentre(center);
    const Colour ink(pan ? 0xffbf80ff : 0xff33ff8c);
    g.setColour(Colours::black);
    g.fillEllipse(circle);
    g.setColour(ink);
    g.drawEllipse(circle, radius * 0.30f);
    const auto angle = (135 + jlimit(0., 1., position) * 270) * MathConstants<double>::pi / 180;
    const float needle = radius * 0.78f;
    g.drawLine(center.x, center.y, center.x + (float)std::cos(angle) * needle,
               center.y + (float)std::sin(angle) * needle, radius * 0.40f);
}

struct ProgramChangeLanes {
    std::map<ID,int> lanes;int count=1;
    explicit ProgramChangeLanes(const jaras::Track &track) {
        std::vector<const jaras::ProgramChangeMarker*> ordered;for(const auto &m:track.programChanges)ordered.push_back(&m);
        std::stable_sort(ordered.begin(),ordered.end(),[](auto a,auto b){return a->position<b->position;});
        double start=-std::numeric_limits<double>::infinity();int lane=0;
        for(auto *m:ordered){if(std::abs(m->position-start)>=.000001){start=m->position;lane=0;}lanes[m->id]=lane++;count=std::max(count,lane);}
    }
};
// ProjectModels.TrackLanes: simultaneous items occupy distinct visual lanes.
struct ItemLanes {
    // Match the Mac layout tolerance for sample rounding on import.
    static constexpr double edgeTolerance = 1.0 / 44100.0;
    std::map<ID, int> lanes;
    struct Placement { int lane = 0, count = 1; };
    std::map<ID, Placement> placements;
    int count = 1;
    static std::vector<const jaras::AudioClip*> references(const jaras::Track &track) {
        std::vector<const jaras::AudioClip*> result;result.reserve(track.clips.size());
        for(const auto &clip:track.clips)result.push_back(&clip);return result;
    }
    explicit ItemLanes(const jaras::Track &track, bool stackedDefault=false):ItemLanes(references(track),jaras::isTeleprompterRole(track.role),track.stackedStems.value_or(stackedDefault)) {}
    explicit ItemLanes(std::vector<const jaras::AudioClip*> ordered,bool preserveOrder=false,bool stacked=false) {
        if (stacked) {
            for (const auto *clip : ordered) { lanes.emplace(clip->id, 0); placements.emplace(clip->id, Placement{}); }
            return;
        }
        std::vector<const jaras::AudioClip *> placed, takes;
        const auto chronological = [preserveOrder](const auto *a, const auto *b) {
            return a->startTime != b->startTime ? a->startTime < b->startTime : !preserveOrder && a->id < b->id;
        };
        std::stable_sort(ordered.begin(), ordered.end(), chronological);
        std::vector<double> ends;
        for (const auto *clip : ordered) {
            if (clip->recordingLane) { takes.push_back(clip); continue; }
            auto at = std::find_if(ends.begin(), ends.end(), [&](double end) { return end <= clip->startTime + edgeTolerance; });
            const int lane = (int)(at - ends.begin());
            if (at == ends.end()) ends.push_back(clip->startTime + clip->duration);
            else *at = clip->startTime + clip->duration;
            lanes[clip->id] = lane; placed.push_back(clip); count = std::max(count, lane + 1);
        }
        std::sort(takes.begin(), takes.end(), [&](const auto *a, const auto *b) {
            return a->recordingLane != b->recordingLane ? a->recordingLane < b->recordingLane : chronological(a,b);
        });
        for (const auto *clip : takes) {
            int lane = 0;
            for (const auto *other : placed)
                if (other->startTime < clip->startTime + clip->duration - edgeTolerance && other->startTime + other->duration > clip->startTime + edgeTolerance)
                    lane = std::max(lane, lanes.at(other->id) + 1);
            lanes[clip->id] = lane; placed.push_back(clip); count = std::max(count, lane + 1);
        }
        // Only items connected by a real temporal overlap share vertical space.
        // An isolated clip fills the row even if other songs have multiple takes.
        for (size_t first=0; first<ordered.size();) {
            size_t last=first+1;
            double end=ordered[first]->startTime+ordered[first]->duration;
            while(last<ordered.size() && ordered[last]->startTime<end-edgeTolerance) {
                end=std::max(end,ordered[last]->startTime+ordered[last]->duration);++last;
            }
            std::set<int> used;
            for(size_t i=first;i<last;++i)used.insert(lanes.at(ordered[i]->id));
            std::map<int,int> compact;int next=0;for(int lane:used)compact.emplace(lane,next++);
            for(size_t i=first;i<last;++i)placements.emplace(ordered[i]->id,Placement{compact.at(lanes.at(ordered[i]->id)),(int)used.size()});
            first=last;
        }
    }
    // During capture, layout changes only when the growing take crosses the
    // start of another item. Waveform growth alone does not rebuild track rows.
    static bool growRecordingClip(jaras::AudioClip &clip, double duration,
                                  const std::vector<const jaras::AudioClip *> &others) {
        const double before = clip.startTime + clip.duration;
        const double after = clip.startTime + duration;
        clip.duration = duration;
        return std::any_of(others.begin(), others.end(), [&](const auto *other) {
            return other->id != clip.id && before <= other->startTime + edgeTolerance && after > other->startTime + edgeTolerance;
        });
    }
    int lane(const ID &id) const { const auto at = lanes.find(id); return at == lanes.end() ? 0 : at->second; }
    Placement placement(const ID &id) const { const auto at=placements.find(id);return at==placements.end()?Placement{}:at->second; }
    struct Geometry { float top, height; };
    Geometry geometry(const ID &id, float bodyHeight, bool recording = false) const {
        const auto p=recording?Placement{lane(id),count}:placement(id);
        const float height=bodyHeight/std::max(1,p.count);
        return {p.lane*height,height};
    }
};
// ClipRepetitionBoundaries: show visible source repeats, skipping subpixel seams.
inline std::vector<float> itemLoopSeams(const jaras::AudioClip &clip, juce::Rectangle<float> bounds, float viewportWidth, double scale, const ClipTempo *timing = nullptr) {
    std::vector<float> result;
    const double length=clip.loopLength.value_or(0);
    if(length<=0 || scale<=0 || !std::isfinite(length)) return result;
    const double lower=std::max(1e-6,(-bounds.getX()-4)/scale),upper=std::min(clip.duration-1e-6,(viewportWidth-bounds.getX()+4)/scale);
    const auto append=[&](double start,double end,double source,double rate) {
        if(rate<=0 || !std::isfinite(rate))return;
        const double interval=length/rate,offset=source-clip.loopStart.value_or(0);
        const double phase=std::fmod(std::fmod(offset,length)+length,length),origin=start+(length-phase)/rate;
        const double from=std::max(lower,start),to=std::min(upper,end);
        const double skip=std::max(1.,std::ceil(10/scale/interval)),step=interval*skip;
        double position=origin+std::ceil(std::max(0.,std::ceil((from-origin)/interval))/skip)*step;
        for(;position<=to;) {
            const float x=bounds.getX()+(float)(position*scale);
            if(result.empty() || x-result.back()>=9.999f)result.push_back(x);
            const double next=position+step;if(next<=position)break;position=next;
        }
    };
    if(timing)for(const auto &span:timing->spans)
        append(span.start-clip.startTime,span.end-clip.startTime,span.source,span.rate);
    else append(0,clip.duration,clip.sourceOffset,clip.playbackRate);
    return result;
}
inline Path itemOutline(const jaras::AudioClip &clip, juce::Rectangle<float> r, float viewportWidth, double scale, const ClipTempo *timing = nullptr) {
    Path path;
    const float radius=r.getWidth()<20 ? 0 : 3;
    const auto seams=itemLoopSeams(clip,r,viewportWidth,scale,timing);
    if(seams.empty()) {path.addRoundedRectangle(r,radius);return path;}
    const float left=r.getX(),right=r.getRight(),top=r.getY(),bottom=r.getBottom(),depth=std::min(5.f,r.getHeight()/3);
    path.startNewSubPath(left+radius,top);path.lineTo(right-radius,top);path.quadraticTo(right,top,right,top+radius);
    path.lineTo(right,bottom-radius);path.quadraticTo(right,bottom,right-radius,bottom);
    for(auto at=seams.rbegin();at!=seams.rend();++at) if(*at>left+radius && *at<right-radius) {
        path.lineTo(std::min(right-radius,*at+4),bottom);path.lineTo(*at,bottom-depth);path.lineTo(std::max(left+radius,*at-4),bottom);
    }
    path.lineTo(left+radius,bottom);path.quadraticTo(left,bottom,left,bottom-radius);path.lineTo(left,top+radius);path.quadraticTo(left,top,left+radius,top);path.closeSubPath();return path;
}
// GridSelectionItem geometry is shared by drawing and hit testing.
struct ItemHeader {
    // Same screen density as GridSelectionItem on Apple platforms.
    static constexpr double pinnedMinimumScale = 23.47981560587109;
    static constexpr double volumeMinimumScale = 1.065964770560176;
    static constexpr double fxAndPanMinimumScale = 2.035375406750012;
    static constexpr float headerScale = 1.1f;
    static constexpr float height = 17.f;
    static bool pinsAtScale(double pixelsPerSecond) { return pixelsPerSecond >= pinnedMinimumScale; }
    enum Control { none, mute, fx, phase, pan, gain, fadeIn, fadeOut, fadeInCurve, fadeInSCurve, fadeOutCurve, fadeOutSCurve };
    enum ViewOption { volumeLine = 1, volumeKnob = 2, panKnob = 4, muteButton = 8, fadeout = 16, fxItem = 32 };
    static constexpr const char *viewKey = "jaras.timeline.itemView";
    bool showsVolumeLine = false;
    juce::Rectangle<float> item, visible, muteRect, fxRect, phaseRect, panRect, panLabel, gainRect, gainLabel;
    float titleLeft = 0;
    std::optional<float> previousTitleLeft;
    bool editable = false, midi = false, showsFadeHandles = false;
    ItemHeader(juce::Rectangle<float> bounds, float viewportWidth, const jaras::Track &track, const jaras::AudioClip &clip, const String & = {}, bool hidden = false, double pixelsPerSecond = pinnedMinimumScale, bool = false,
               std::optional<float> measuredTitleWidth = std::nullopt, int viewOptions = 0)
        : item(bounds), editable(jaras::fixedTrackName(track.role).empty() || (clip.audioFile && clip.audioFile->path.rfind("Videos/",0)==0)), midi(bool(clip.midi)), showsFadeHandles((viewOptions & fadeout) && jaras::itemSupportsFades(track, clip)) {
        const float titleWidth = measuredTitleWidth.value_or(0.f);
        const float titleSpan = std::max(24.f, std::ceil(titleWidth)) + 14.f;
        const float clipped = -(bounds.getX() + 6.f);
        // FX-Item shows the FX button on every item; without it, only items with an
        // inserted effect show it. It follows Mute, or takes its place when Mute is hidden.
        const bool fxButton = editable && !hidden && ((viewOptions & fxItem) != 0 || hasInsertedFX(clip));
        const bool hasControls = fxButton || (editable && !hidden && (viewOptions & (volumeKnob | muteButton | panKnob)));
        showsVolumeLine = editable && (viewOptions & volumeLine);
        const bool reveal = !hasControls && clipped > 0.f && std::min(bounds.getRight(), viewportWidth) >= titleSpan && bounds.getWidth() >= 2 * titleSpan;
        const float left = reveal ? viewportWidth - std::fmod(clipped, viewportWidth)
            : hasControls && pinsAtScale(pixelsPerSecond) ? std::max(0.f, bounds.getX()) : bounds.getX();
        if (reveal) previousTitleLeft = (clipped < viewportWidth ? bounds.getX() : left - viewportWidth) + 6.f;
        visible = {left, bounds.getY(), reveal ? titleSpan : std::max(0.f, bounds.getRight() - left), std::min(height, bounds.getHeight())};
        titleLeft = left + 6.f;
        if (hasControls) {
            float x = visible.getX() + 2.f;
            const float end = std::min(visible.getRight(), viewportWidth);
            auto place = [&](bool shown, float width, juce::Rectangle<float>& control) {
                if (!shown || x + width + 24.f > end) return;
                control = {x, visible.getY(), width, visible.getHeight()};
                x += width + 2.f;
                titleLeft = x + 2.f;
            };
            place((viewOptions & volumeKnob) != 0, 15.f * headerScale, gainRect);
            place((viewOptions & muteButton) != 0, 31.f * headerScale, muteRect);
            place(fxButton, 31.f * headerScale, fxRect);
            place((viewOptions & panKnob) != 0, 15.f * headerScale, panRect);
        }
    }
    static bool hasInsertedFX(const jaras::AudioClip &clip) {
        return clip.fxJSON && !list(get(JSON::parse(text(*clip.fxJSON)), "inserted")).isEmpty();
    }
    juce::Rectangle<float> nameRect() const {
        return {titleLeft, visible.getY(), std::max(0.f, visible.getRight() - titleLeft - 4), visible.getHeight()};
    }
    int resizeSide(Point<float> point) const {
        if (point.y < item.getY() || point.y >= item.getBottom()) return 0;
        const float tolerance = std::min(10.f, std::max(2.f, item.getWidth() / 2));
        const float left = std::abs(point.x - item.getX()), right = std::abs(point.x - item.getRight());
        return std::min(left, right) <= tolerance ? (left <= right ? -1 : 1) : 0;
    }
    static const MouseCursor &fadeCursor(bool left) {
        static const auto make = [](bool in) {
            Image image(Image::ARGB, 32, 32, true); Graphics g(image);
            Path curve; curve.startNewSubPath(6, in ? 26.f : 6.f);
            curve.cubicTo(14, in ? 26.f : 6.f, 16, in ? 6.f : 26.f, 26, in ? 6.f : 26.f);
            g.setColour(Colour(0xff54ff93)); g.strokePath(curve, PathStrokeType(6, PathStrokeType::curved, PathStrokeType::rounded));
            g.setColour(Colours::white); g.strokePath(curve, PathStrokeType(3, PathStrokeType::curved, PathStrokeType::rounded));
            return MouseCursor(image, 8, 8, 2.f);
        };
        static const auto fadeIn = make(true), fadeOut = make(false);
        return left ? fadeIn : fadeOut;
    }
    static String gainText(double value) { return value <= 0 ? String::fromUTF8("−∞ dB") : (value >= 1 ? "+" : "") + String(20*std::log10(value),1)+" dB"; }
    static String panText(double value) { return std::abs(value)<.005 ? "Center" : String(value<0 ? "L-" : "R-")+String(roundToInt(std::abs(value)*100))+"%"; }
    juce::Rectangle<float> fadeRect(const jaras::AudioClip &clip, bool left) const {
        if (!editable || !showsFadeHandles || clip.duration<=0 || item.getWidth()<20 || item.getHeight()<25) return {};
        const float x = left ? item.getX() + item.getWidth()*(float)(jlimit(0.,clip.duration,clip.fadeIn.value_or(0))/clip.duration)
                             : item.getRight() - item.getWidth()*(float)(jlimit(0.,clip.duration,clip.fadeOut.value_or(0))/clip.duration);
        return {jlimit(item.getX(),item.getRight()-7,x-3.5f),item.getY()+18,7,7};
    }
    static bool isShape(Control control) { return control >= fadeInCurve && control <= fadeOutSCurve; }
    static bool shapeIn(Control control) { return control == fadeInCurve || control == fadeInSCurve; }
    static bool shapeS(Control control) { return control == fadeInSCurve || control == fadeOutSCurve; }
    static std::optional<double> &shapeValue(jaras::AudioClip &clip, Control control) {
        if (control == fadeInCurve) return clip.fadeInCurve;
        if (control == fadeInSCurve) return clip.fadeInSCurve;
        if (control == fadeOutCurve) return clip.fadeOutCurve;
        return clip.fadeOutSCurve;
    }
    juce::Rectangle<float> shapeRect(const jaras::AudioClip &clip, bool left, bool s) const {
        const double amount = jlimit(0., clip.duration, (left ? clip.fadeIn : clip.fadeOut).value_or(0));
        const float width = item.getWidth() * (float)(amount / std::max(.000001, clip.duration));
        const float top = item.getY() + 18, height = item.getBottom() - 2 - top;
        if (!editable || !showsFadeHandles || width < 26 || height < 24) return {};
        const jaras::FadeCurve curve((left ? clip.fadeInCurve : clip.fadeOutCurve).value_or(0),
                                     (left ? clip.fadeInSCurve : clip.fadeOutSCurve).value_or(1));
        const double level = s ? .25 : .75;
        double low = 0, high = 1;
        for (int i = 0; i < 24; ++i) { const auto middle = (low + high) / 2; if (curve.value(middle) < level) low = middle; else high = middle; }
        const float x = (float)((low + high) / 2) * width;
        return {(left ? item.getX() + x : item.getRight() - x) - 3, top + (float)(1 - level) * height - 3, 6, 6};
    }
    juce::Rectangle<float> gainBody() const {
        const float bottom = std::min(3.f, item.getHeight() / 4);
        const float top = std::min(height + 4, std::max(0.f, item.getHeight() - bottom - 8));
        return item.withTrimmedTop(top).withTrimmedBottom(bottom);
    }
    static double gainFraction(double gain) {
        const double db = std::clamp(20. * std::log10(std::max(.001, gain)), -60., jaras::AudioClip::maximumGainDecibels);
        return .5 + db / (db >= 0 ? 2 * jaras::AudioClip::maximumGainDecibels : 120.);
    }
    static double moveGainLine(double gain, double delta, float height) {
        const double fraction = std::clamp(gainFraction(gain) - delta / std::max(1.f, height), 0., 1.);
        const double db = (fraction - .5) * (fraction >= .5 ? 2 * jaras::AudioClip::maximumGainDecibels : 120.);
        return fraction == 0 ? 0. : std::pow(10., db / 20.);
    }
    juce::Rectangle<float> gainLine(double gain) const {
        const auto body = gainBody();
        if (!showsVolumeLine || body.getWidth() <= 0 || body.getHeight() < 1) return {};
        const float y = body.getBottom() - float(gainFraction(gain) * body.getHeight());
        return {body.getX(), std::clamp(y - .5f, item.getY(), item.getBottom() - 1.f), body.getWidth(), 1};
    }
    bool hitsGainLine(Point<float> point, const jaras::AudioClip& clip) const {
        const auto line = gainLine(clip.gain.value_or(1));
        return !line.isEmpty() && resizeSide(point) == 0 && line.expanded(0, 4).contains(point);
    }
    Control hit(Point<float> p, const jaras::AudioClip &clip) const {
        if (muteRect.contains(p)) return mute;
        if (fxRect.contains(p)) return fx;
        if (phaseRect.contains(p)) return phase;
        if (panRect.contains(p)) return pan;
        if (gainRect.contains(p)) return gain;
        for (const auto control : {fadeInCurve, fadeInSCurve, fadeOutCurve, fadeOutSCurve}) {
            const auto r = shapeRect(clip, shapeIn(control), shapeS(control));
            if (!r.isEmpty() && r.expanded(3).contains(p)) return control;
        }
        const auto left = fadeRect(clip,true), right = fadeRect(clip,false);
        const bool in = !left.isEmpty() && left.expanded(2).getIntersection(item.withTrimmedTop(17)).contains(p);
        const bool out = !right.isEmpty() && right.expanded(2).getIntersection(item.withTrimmedTop(17)).contains(p);
        if (in && out) return std::abs(p.x-left.getCentreX()) <= std::abs(p.x-right.getCentreX()) ? fadeIn : fadeOut;
        if (in) return fadeIn;
        if (out) return fadeOut;
        return hitsGainLine(p, clip) ? gain : none;
    }
    void draw(Graphics &g, const jaras::AudioClip &clip, std::optional<double> gainOverride = {}, std::optional<double> panOverride = {}) const {
        if (muteRect.isEmpty() && fxRect.isEmpty() && phaseRect.isEmpty() &&
            panRect.isEmpty() && gainRect.isEmpty()) return;
        g.saveState(); g.reduceClipRegion(visible.getSmallestIntegerContainer());
        auto button = [&](juce::Rectangle<float> r, String caption, Colour fill, Colour ink) {
            if (r.isEmpty()) return;
            r=r.reduced(0.f,1.5f);
            g.setColour(fill);
            g.fillRoundedRectangle(r, 3.f);
            g.setColour(ink);
            g.setFont(theme::semiboldFont(10.f).withHeight(10.f));
            g.drawText(caption,r,Justification::centred);
        };
        button(muteRect,"Mute",clip.muted ? theme::trackMute : theme::trackButton,Colours::white);
        if (!fxRect.isEmpty()) {
            const bool hasFX = hasInsertedFX(clip);
            const auto fxInk = !hasFX ? Colours::white : clip.fxBypassed.value_or(false) ? theme::trackMute : theme::green;
            button(fxRect, "FX", theme::trackButton, fxInk);
        }
        if (!phaseRect.isEmpty()) {
            g.setColour(clip.phaseInverted.value_or(false) ? Colours::yellow : Colours::black.withAlpha(.28f)); g.fillRect(phaseRect);
            g.setColour(clip.phaseInverted.value_or(false) ? Colours::black : Colours::white);
            auto centre=phaseRect.getCentre(); g.drawEllipse(centre.x-3.85f,centre.y-3.85f,9.1f,9.1f,1.2f);
            g.drawLine(centre.x-4.95f,centre.y+4.95f,centre.x+4.95f,centre.y-4.95f,1.2f);
        }
        if (!panRect.isEmpty())
            drawMixerKnob(g, panRect.getCentre(), 4.95f, (panOverride.value_or(clip.pan.value_or(0)) + 1) / 2, true);
        if (!gainRect.isEmpty()) {
            const auto gain = gainOverride.value_or(clip.gain.value_or(1));
            drawMixerKnob(g, gainRect.getCentre(), 4.95f, (20 * std::log10(std::max(.000001, gain)) + 60) / (jaras::AudioClip::maximumGainDecibels + 60), false);
        }
        g.restoreState();
    }
    void drawFades(Graphics &g, const jaras::AudioClip &clip) const {
        if (!editable || !showsFadeHandles || clip.duration<=0) return;
        const float top=item.getY()+18, bottom=item.getBottom()-2;
        const bool hasCurve = bottom > top && (clip.fadeIn.value_or(0) > 0 || clip.fadeOut.value_or(0) > 0);
        if (!hasCurve && (item.getWidth()<20 || item.getHeight()<25)) return;
        g.saveState(); g.reduceClipRegion(item.getSmallestIntegerContainer());
        for (bool left : {true,false}) {
            const double amount=jlimit(0.,clip.duration,(left ? clip.fadeIn : clip.fadeOut).value_or(0));
            if (amount>0 && bottom>top) {
                const float width=item.getWidth()*(float)(amount/clip.duration), x1=left ? item.getX() : item.getRight()-width, x2=x1+width;
                const jaras::FadeCurve shape((left ? clip.fadeInCurve : clip.fadeOutCurve).value_or(0), (left ? clip.fadeInSCurve : clip.fadeOutSCurve).value_or(1));
                const int steps = jlimit(16, 128, (int)std::ceil(std::min(128.f, width)));
                Path curve;
                for (int i = 0; i <= steps; ++i) {
                    const double t = (double)i / steps;
                    const float x = x1 + (float)t * width, y = bottom - (float)shape.value(left ? t : 1-t) * (bottom-top);
                    if (i == 0) curve.startNewSubPath(x,y); else curve.lineTo(x,y);
                }
                Path shade(curve); shade.lineTo(x2,top); shade.lineTo(x1,top); shade.closeSubPath();
                g.setColour(Colours::black.withAlpha(.25f)); g.fillPath(shade);
                g.setColour(Colours::white.withAlpha(.95f)); g.strokePath(curve,PathStrokeType(1));
            }
            for (bool s : {false, true}) {
                const auto r = shapeRect(clip,left,s); if (r.isEmpty()) continue;
                g.setColour(Colours::black.withAlpha(.8f)); g.fillEllipse(r);
                g.setColour(Colours::white.withAlpha(.95f)); g.drawEllipse(r,1);
            }
            const auto r=fadeRect(clip,left); if (r.isEmpty()) continue;
            Path grip; grip.addTriangle(left?r.getX():r.getRight(),r.getY(),left?r.getRight():r.getX(),r.getY(),left?r.getX():r.getRight(),r.getBottom());
            g.setColour(Colours::white.withAlpha(.85f)); g.fillPath(grip);
        }
        g.restoreState();
    }
};
}
