#pragma once
#include "Common.h"
#include "AudioFormats.h"
#include "ClipEditing.h"
#include "ClipTempo.h"
#include "TimelineSnapping.h"
#include "../../Core/Tracks/ElasticTime.hpp"
#include <atomic>
#include <optional>

// Audio quantize, as on the Mac (AudioQuantize.swift): place the transients
// of selected audio items of one track on the project grid, the way MIDI
// notes are quantized. Items move by their first hit and stretch with elastic
// points for the others; cutting them at the transients is a separate step.
// Each cut sits a short pre-roll before the transient, so the attack is
// never lost.
namespace catlive::audioQuantize {
struct Grid {
    static constexpr int divisions[] = {1, 2, 4, 8, 16, 32, 64, 128};
    int division = 16;
    // The MIDI Preview's modes, in its menu order: straight, triplet, dotted, swing.
    int mode = 0;
    double swing = .5;
    double step() const {
        return 4. / std::max(1, division) * (mode == 1 ? 2. / 3. : mode == 2 ? 1.5 : 1.);
    }
    double line(int64_t index) const {
        return double(index) * step() + (mode == 3 && index % 2 != 0 ? step() * std::clamp(swing, 0., .95) : 0.);
    }
    double snap(double quarters) const {
        if (!std::isfinite(quarters)) return 0;
        const auto center = int64_t(std::max(0., quarters) / step());
        double best = line(std::max<int64_t>(0, center - 2));
        for (auto index = std::max<int64_t>(0, center - 2); index <= center + 2; ++index)
            if (std::abs(line(index) - quarters) < std::abs(best - quarters)) best = line(index);
        return best;
    }
};

struct Settings {
    Grid grid;
    double strength = 1;
    // Seconds kept before each transient.
    double preRoll = .004;
    // Short fades on the new edges avoid clicks.
    double edgeFadeIn = .001, edgeFadeOut = .006;
};

using Sections = std::vector<timelineGrid::Section>;
inline Sections sections(const jaras::Song &song, double until) {
    return timelineGrid::rulerSections(song, std::max(1., until));
}

// Snaps a timeline time to the nearest grid line of the tempo section that holds it.
inline double snap(double time, const Grid &grid, const Sections &sections) {
    if (!std::isfinite(time) || sections.empty()) return time;
    const auto *section = &sections.front();
    for (const auto &candidate : sections) if (candidate.start <= time) section = &candidate;
    double best = section->timeAt(grid.snap(section->quartersTo(time)));
    // The next section starts on its own first grid line.
    for (const auto &next : sections)
        if (next.start > section->start) {
            if (std::abs(next.start - time) < std::abs(best - time)) best = next.start;
            break;
        }
    return std::max(0., best);
}

// Grid line times between from and to, at most limit lines.
inline std::vector<double> lines(const Grid &grid, const Sections &sections, double from, double to, size_t limit = 8192) {
    std::vector<double> result;
    if (!(to > from) || !(grid.step() > 0)) return result;
    for (const auto &section : sections) {
        if (!(section.end > from && section.start < to)) continue;
        const double first = section.quartersTo(std::max(from, section.start));
        const double last = section.quartersTo(std::min(to, section.end));
        auto index = std::max<int64_t>(0, int64_t(std::floor(first / grid.step())) - 1);
        while (result.size() < limit) {
            const double quarters = grid.line(index);
            if (quarters > last + 1e-6) break;
            const double time = section.timeAt(quarters);
            if (time >= from && time <= to && time < section.end - 1e-6) result.push_back(time);
            ++index;
        }
    }
    return result;
}

// Onset detection tuned for percussive material. Cuts are never closer than
// the minimum gap, and the earliest transient of a close group wins so the
// first attack is always kept.
struct Analysis {
    double sampleRate = 48000;
    int hop = 120;
    // Frame energy in dB of the emphasized signal.
    std::vector<float> levels;
    float peakLevel = -120;
    // Mono amplitude, for refining an onset to the sample.
    std::vector<float> samples;
};
inline Analysis analyze(std::vector<float> samples, double sampleRate) {
    Analysis result;
    result.sampleRate = sampleRate;
    result.hop = std::max(16, int(sampleRate * .0025));
    const size_t hop = size_t(result.hop), window = hop * 4;
    // Pre-emphasis favours the bright attack over the body of the drum.
    std::vector<float> emphasized(samples.size());
    float previous = 0;
    for (size_t index = 0; index < samples.size(); ++index) {
        emphasized[index] = samples[index] - .95f * previous;
        previous = samples[index];
    }
    result.levels.reserve(samples.size() / hop + 1);
    for (size_t frame = 0; frame < samples.size(); frame += hop) {
        const auto end = std::min(samples.size(), frame + window);
        float sum = 0;
        for (auto index = frame; index < end; ++index) sum += emphasized[index] * emphasized[index];
        result.levels.push_back(10.f * std::log10(sum / float(std::max<size_t>(1, end - frame)) + 1e-12f));
    }
    if (!result.levels.empty()) result.peakLevel = *std::max_element(result.levels.begin(), result.levels.end());
    result.samples = std::move(samples);
    return result;
}
// Walks back from the attack peak to where the hit starts rising.
inline double refine(int frame, const Analysis &analysis) {
    const auto &samples = analysis.samples;
    const double rate = analysis.sampleRate;
    const int center = frame * analysis.hop;
    const int searchStart = std::max(0, center - analysis.hop * 2);
    const int searchEnd = std::min(int(samples.size()), center + int(rate * .015));
    if (searchEnd <= searchStart) return center / rate;
    int peakIndex = searchStart;
    float peak = 0;
    for (int index = searchStart; index < searchEnd; ++index)
        if (std::abs(samples[size_t(index)]) > peak) { peak = std::abs(samples[size_t(index)]); peakIndex = index; }
    if (peak <= 0) return center / rate;
    const float threshold = peak * .08f;
    const int floor = std::max(0, center - analysis.hop * 4);
    int index = peakIndex;
    // A short window of quiet samples marks the start of the attack.
    const int quietRun = std::max(4, int(rate * .0004));
    int quiet = 0;
    while (index > floor) {
        --index;
        if (std::abs(samples[size_t(index)]) < threshold) {
            if (++quiet >= quietRun) { index += quiet; break; }
        } else quiet = 0;
    }
    return index / rate;
}
// Onset times in seconds from the start of the analysed samples.
// Sensitivity 0...1: higher finds softer hits.
inline std::vector<double> onsets(const Analysis &analysis, double sensitivity, double minimumGap) {
    const auto &levels = analysis.levels;
    if (levels.size() <= 3) return {};
    const float amount = float(std::clamp(sensitivity, 0., 1.));
    const float rise = 3 + (1 - amount) * 9;     // dB jump within 5 ms
    const float gate = -50 + (1 - amount) * 30;  // dB below the loudest frame
    const int gapFrames = std::max(1, int(minimumGap * analysis.sampleRate / double(analysis.hop)));
    const int count = int(levels.size());
    const auto jump = [&](int frame) {
        return levels[size_t(frame)] - std::min(levels[size_t(frame - 1)], levels[size_t(frame - 2)]);
    };
    std::vector<double> result;
    int lastAccepted = -gapFrames;
    for (int frame = 2; frame < count; ++frame) {
        const float rising = jump(frame);
        if (rising < rise) continue;
        // Local maximum of the jump over ±3 frames.
        bool isPeak = true;
        for (int other = std::max(2, frame - 3); other <= std::min(count - 1, frame + 3); ++other) {
            if (other == frame) continue;
            const float otherJump = jump(other);
            if (otherJump > rising || (otherJump == rising && other < frame)) { isPeak = false; break; }
        }
        if (!isPeak) continue;
        float loudest = levels[size_t(frame)];
        for (int other = frame; other < std::min(count, frame + 8); ++other) loudest = std::max(loudest, levels[size_t(other)]);
        if (loudest < analysis.peakLevel + gate) continue;
        if (frame - lastAccepted < gapFrames) continue;
        lastAccepted = frame;
        result.push_back(refine(frame, analysis));
    }
    return result;
}

// The source audio of a selected item, ready for detection and drawing.
struct Source {
    ID item;
    // Timeline placement of the source: tempo segments and elastic spans.
    std::vector<ClipTempo::Span> spans;
    double sourceStart = 0, sampleRate = 48000;
    Analysis analysis;
    // Peak amplitude per envelopeStep seconds of source, for drawing.
    std::vector<float> envelope;
    double envelopeStep = .001;

    // Maps a source time of this item to the timeline.
    std::optional<double> timeline(double source) const {
        for (const auto &span : spans) {
            if (!(span.rate > 0)) continue;
            const double first = span.source, last = first + (span.end - span.start) * span.rate;
            if (source >= first - 1e-6 && source <= last + 1e-6) return span.start + (source - first) / span.rate;
        }
        return {};
    }
    // Maps a timeline time inside the item to its source time.
    std::optional<double> sourceAt(double time) const {
        for (const auto &span : spans)
            if (time >= span.start - 1e-6 && time <= span.end + 1e-6) return span.source + (time - span.start) * span.rate;
        return {};
    }
    // Detected transients as timeline times. An elastic item can play the
    // same source more than once, so every span is mapped.
    std::vector<double> transients(double sensitivity, double minimumGap) const {
        auto found = onsets(analysis, sensitivity, minimumGap);
        for (auto &onset : found) onset += sourceStart;
        std::vector<double> result;
        for (const auto &span : spans) {
            if (!(span.rate > 0) || !(span.end > span.start)) continue;
            const double first = span.source, last = first + (span.end - span.start) * span.rate;
            for (const double onset : found)
                if (onset >= first - 1e-6 && onset < last - 1e-6)
                    result.push_back(span.start + std::max(0., onset - first) / span.rate);
        }
        std::sort(result.begin(), result.end());
        std::vector<double> unique;
        for (const double time : result) if (unique.empty() || time - unique.back() > .002) unique.push_back(time);
        return unique;
    }
};

inline constexpr double maximumSeconds = 20. * 60;

// Reads the item's source span as mono samples. Runs off the message thread.
// Errors carry the English text, which the panel translates.
inline Source read(const ID &item, std::vector<ClipTempo::Span> spans, const File &file,
                   const std::function<bool()> &cancelled) {
    if (spans.empty()) throw std::runtime_error("Could not read this audio item.");
    double first = spans.front().source, last = first;
    for (const auto &span : spans) {
        first = std::min(first, span.source);
        last = std::max(last, span.source + (span.end - span.start) * span.rate);
    }
    if (!(last > first) || last - first > maximumSeconds)
        throw std::runtime_error("This audio item is too long to quantize.");
    AudioFormatManager formats;
    registerAudioFormats(formats);
    std::unique_ptr<AudioFormatReader> reader(openStreamingAudio(formats, file, cancelled));
    if (!reader || !(reader->sampleRate > 0)) throw std::runtime_error("Could not read this audio item.");
    const double rate = reader->sampleRate;
    const auto length = reader->lengthInSamples;
    const auto startFrame = std::min<int64>(length, int64(std::max(0., first) * rate));
    const auto wanted = std::min<int64>(length - startFrame, int64(std::llround((last - first) * rate)));
    if (wanted <= 0) throw std::runtime_error("Could not read this audio item.");
    const bool stereo = reader->numChannels > 1;
    AudioBuffer<float> block(2, 16384);
    std::vector<float> mono;
    mono.reserve(size_t(wanted));
    while (int64(mono.size()) < wanted) {
        if (cancelled && cancelled()) throw std::runtime_error("cancelled");
        const int requested = int(std::min<int64>(16384, wanted - int64(mono.size())));
        AudioBuffer<float> pcm(block.getArrayOfWritePointers(), 2, requested);
        if (!readStreamingAudio(*reader, pcm, startFrame + int64(mono.size()), cancelled)) break;
        const float *left = pcm.getReadPointer(0), *right = pcm.getReadPointer(1);
        for (int frame = 0; frame < requested; ++frame)
            mono.push_back(stereo ? .5f * (left[frame] + right[frame]) : left[frame]);
    }
    if (mono.empty()) throw std::runtime_error("Could not read this audio item.");
    Source source;
    source.item = item;
    source.spans = std::move(spans);
    source.sourceStart = double(startFrame) / rate;
    source.sampleRate = rate;
    const size_t bin = size_t(std::max(1, int(rate * .001)));
    source.envelopeStep = double(bin) / rate;
    source.envelope.reserve(mono.size() / bin + 1);
    for (size_t index = 0; index < mono.size(); index += bin) {
        float peak = 0;
        for (size_t sample = index; sample < std::min(mono.size(), index + bin); ++sample) peak = std::max(peak, std::abs(mono[sample]));
        source.envelope.push_back(peak);
    }
    source.analysis = analyze(std::move(mono), rate);
    return source;
}

// The selected audio items when they all sit on one standard track.
enum class Problem { none, empty, severalTracks, notAudio, unsupported };
struct Selection {
    Problem problem = Problem::empty;
    const jaras::Track *track = nullptr;
    std::vector<const jaras::AudioClip *> items;
};
inline bool audioItem(const jaras::Track &track, const jaras::AudioClip &clip) {
    return !clip.midi && !clip.text && !clipEditing::projection(clip) && (clip.audioFile || track.audioFile);
}
inline Selection select(const std::set<ID> &ids, const jaras::Song &song) {
    Selection result;
    if (ids.empty()) return result;
    for (const auto &track : song.tracks)
        for (const auto &clip : track.clips)
            if (ids.count(clip.id)) {
                if (result.track && result.track != &track) { result.problem = Problem::severalTracks; result.items.clear(); return result; }
                result.track = &track;
                result.items.push_back(&clip);
            }
    if (!result.track) return result;
    std::sort(result.items.begin(), result.items.end(), [](auto *a, auto *b) { return a->startTime < b->startTime; });
    if (!jaras::fixedTrackName(result.track->role).empty() ||
        std::any_of(result.items.begin(), result.items.end(), [&](auto *clip) { return !audioItem(*result.track, *clip); })) {
        result.problem = Problem::notAudio;
        return result;
    }
    if (std::any_of(result.items.begin(), result.items.end(), [](auto *clip) { return !(clip->duration > .02); })) {
        result.problem = Problem::unsupported;
        return result;
    }
    result.problem = Problem::none;
    return result;
}
// The English text of the problem; the panel translates it.
inline const char *message(Problem problem) {
    switch (problem) {
        case Problem::severalTracks: return "The selected items must be on the same track.";
        case Problem::notAudio: return "Quantize works only with audio items.";
        case Problem::unsupported: return "The selected items are too short to quantize.";
        default: return "Select 1 or more audio items on one track.";
    }
}

// Source progress of the item at a timeline time, on its current elastic timing.
inline std::optional<double> elasticSourceProgress(const jaras::AudioClip &clip, const jaras::Song &song, double time) {
    const ClipTempo timing(clip, &song);
    const double length = timing.unwarpedSourceLength * clip.elasticSourceScale;
    if (!(length > 0) || !(clip.duration > 0)) return {};
    return (timing.sourceAt(time) - clip.sourceOffset) / length;
}

// Shortens an item at its end, keeping its elastic timing.
inline jaras::AudioClip cropped(const jaras::AudioClip &item, double duration, const jaras::Song &song) {
    if (!(duration < item.duration - 1e-6)) return item;
    auto next = item;
    const double keep = duration / item.duration;
    const auto prefix = [keep](std::vector<double> &peaks) { peaks.resize(std::min(peaks.size(), size_t(std::llround(double(peaks.size()) * keep)))); };
    prefix(next.waveform);
    for (auto &channel : next.waveformChannels) prefix(channel);
    next.duration = duration;
    if (item.elasticPoints.empty()) return next;
    const double length = ClipTempo(item, &song).unwarpedSourceLength * item.elasticSourceScale;
    const auto end = elasticSourceProgress(item, song, item.startTime + duration);
    if (!end || !(*end > 1e-6) || !(length > 0)) {
        next.elasticPoints.clear();
        next.elasticSourceScale = 1;
        return next;
    }
    next.elasticPoints.clear();
    for (const auto &point : item.elasticPoints)
        if (point.position * item.duration < duration - .0005 && point.source < *end - 1e-6)
            next.elasticPoints.push_back({point.position / keep, point.source / *end});
    auto plain = next;
    plain.elasticPoints.clear();
    const double base = ClipTempo(plain, &song).unwarpedSourceLength;
    if (next.elasticPoints.empty() || !jaras::elastic::valid(next.elasticPoints) || !(base > 0)) {
        next.elasticPoints.clear();
        next.elasticSourceScale = 1;
    } else {
        const double scale = length * *end / base;
        next.elasticSourceScale = std::abs(scale - 1) < 1e-9 ? 1 : scale;
    }
    return next;
}

// Elastic points that pin each hit of the item to its quantized time. Empty
// when nothing needs to stretch. A hit that would need more than a 2x
// stretch, or lands on the hit before it, follows its neighbours.
inline std::optional<std::vector<jaras::ElasticPoint>> quantizedElasticPoints(
    const jaras::AudioClip &item, double start, const std::vector<double> &hits,
    const std::function<double(double)> &target, const jaras::Song &song) {
    if (!(item.duration > 0)) return {};
    std::vector<jaras::ElasticPoint> points;
    std::vector<double> original;
    bool stretched = false;
    for (const double hit : hits) {
        const double was = (hit - item.startTime) / item.duration;
        const double now = (target(hit) - start) / item.duration;
        const auto source = elasticSourceProgress(item, song, hit);
        if (!(was > .0005) || !(now > .0005) || !(now < .995) || !source) continue;
        const double lastNow = points.empty() ? 0 : points.back().position;
        const double lastWas = original.empty() ? 0 : original.back();
        const double lastSource = points.empty() ? 0 : points.back().source;
        if (!(now > lastNow + .0005) || !(*source > lastSource + 1e-6) || !(*source < .999999)) continue;
        const double ratio = (was - lastWas) / (now - lastNow);
        if (!(ratio >= .5 && ratio <= 2)) continue;
        if (std::abs(now - was) * item.duration > .0005) stretched = true;
        points.push_back({now, *source});
        original.push_back(was);
    }
    // The tail after the last hit also stays within a 2x stretch.
    while (!points.empty()) {
        const double ratio = (1 - original.back()) / (1 - points.back().position);
        if (ratio >= .5 && ratio <= 2) break;
        points.pop_back();
        original.pop_back();
    }
    if (points.empty() || !(stretched || !item.elasticPoints.empty()) || !jaras::elastic::valid(points)) return {};
    return points;
}

// Cuts the selected items a short pre-roll before each transient, so every
// hit becomes its own item. Returns every resulting piece; sources maps each
// new piece to the item it was cut from.
inline std::set<ID> cutAtTransients(jaras::Song &song, const std::set<ID> &ids, std::vector<double> transients,
                                    const Settings &settings, std::map<ID, ID> *sources = nullptr) {
    const auto selection = select(ids, song);
    if (selection.problem != Problem::none) return {};
    const auto trackID = selection.track->id;
    auto track = std::find_if(song.tracks.begin(), song.tracks.end(), [&](const auto &row) { return row.id == trackID; });
    const double preRoll = std::max(0., settings.preRoll);
    std::set<ID> pieces, created;
    for (const auto *item : selection.items) pieces.insert(item->id);
    transients.erase(std::remove_if(transients.begin(), transients.end(), [](double time) { return !std::isfinite(time); }), transients.end());
    std::sort(transients.begin(), transients.end());
    for (const double anchor : transients) {
        const double cut = anchor - preRoll;
        std::set<ID> containing;
        for (const auto &clip : track->clips)
            if (pieces.count(clip.id) && cut > clip.startTime + .002 && cut < clip.startTime + clip.duration - .002)
                containing.insert(clip.id);
        if (containing.empty()) continue;
        std::map<ID, ID> split;
        clipEditing::splitSelected(song, containing, cut, &split);
        for (const auto &[right, left] : split) {
            pieces.insert(right);
            created.insert(right);
            // A piece cut again still comes from the original item.
            if (sources) {
                const auto root = sources->find(left);
                sources->emplace(right, root == sources->end() ? left : root->second);
            }
        }
    }
    if (created.empty()) return {};
    // Short fades on the new edges avoid clicks; the outer fades stay.
    std::vector<size_t> ordered;
    for (size_t index = 0; index < track->clips.size(); ++index) if (pieces.count(track->clips[index].id)) ordered.push_back(index);
    std::sort(ordered.begin(), ordered.end(), [&](size_t a, size_t b) { return track->clips[a].startTime < track->clips[b].startTime; });
    for (size_t position = 0; position < ordered.size(); ++position) {
        auto &piece = track->clips[ordered[position]];
        if (created.count(piece.id) && piece.fadeIn.value_or(0) <= 0) piece.fadeIn = std::min(settings.edgeFadeIn, piece.duration / 4);
        if (position + 1 < ordered.size() && created.count(track->clips[ordered[position + 1]].id))
            piece.fadeOut = std::max(piece.fadeOut.value_or(0), std::min(settings.edgeFadeOut, piece.duration / 4));
    }
    return pieces;
}

// Whether an edit here changed any of the items: their placement, stretch or fades.
inline bool changed(const jaras::Song &before, const jaras::Song &after, const std::set<ID> &ids) {
    std::map<ID, const jaras::AudioClip *> old;
    for (const auto &track : before.tracks) for (const auto &clip : track.clips) if (ids.count(clip.id)) old.emplace(clip.id, &clip);
    size_t found = 0;
    for (const auto &track : after.tracks) for (const auto &clip : track.clips) {
        if (!ids.count(clip.id)) continue;
        ++found;
        const auto at = old.find(clip.id);
        if (at == old.end()) return true;
        const auto &was = *at->second;
        if (was.startTime != clip.startTime || was.duration != clip.duration || was.sourceOffset != clip.sourceOffset ||
            !(was.elasticPoints == clip.elasticPoints) || was.elasticSourceScale != clip.elasticSourceScale ||
            was.fadeIn != clip.fadeIn || was.fadeOut != clip.fadeOut) return true;
    }
    return found != old.size() || before.duration != after.duration;
}

// Quantizes without cutting: every item moves so its first transient lands
// on the grid, and when an item holds more hits they are placed on the grid
// with elastic points.
inline std::set<ID> quantize(jaras::Song &song, const std::set<ID> &ids, std::vector<double> transients,
                             const Settings &settings) {
    const auto selection = select(ids, song);
    if (selection.problem != Problem::none) return {};
    const auto trackID = selection.track->id;
    auto track = std::find_if(song.tracks.begin(), song.tracks.end(), [&](const auto &row) { return row.id == trackID; });
    transients.erase(std::remove_if(transients.begin(), transients.end(), [](double time) { return !std::isfinite(time); }), transients.end());
    std::sort(transients.begin(), transients.end());
    const auto grid = sections(song, std::max(song.duration, (transients.empty() ? 0. : transients.back()) + 60));
    const double strength = std::clamp(settings.strength, 0., 1.);
    const auto target = [&](double time) { return time + (snap(time, settings.grid, grid) - time) * strength; };
    std::vector<size_t> ordered;
    for (size_t index = 0; index < track->clips.size(); ++index) if (ids.count(track->clips[index].id)) ordered.push_back(index);
    std::sort(ordered.begin(), ordered.end(), [&](size_t a, size_t b) { return track->clips[a].startTime < track->clips[b].startTime; });
    std::vector<jaras::AudioClip> moved;
    for (const size_t index : ordered) {
        const auto &item = track->clips[index];
        const double end = item.startTime + item.duration;
        std::vector<double> hits;
        for (const double anchor : transients) if (anchor >= item.startTime - .0005 && anchor < end) hits.push_back(anchor);
        auto next = item;
        if (!hits.empty()) next.startTime = item.startTime + target(hits.front()) - hits.front();
        if (!moved.empty()) next.startTime = std::max(next.startTime, moved.back().startTime + .01);
        next.startTime = std::max(0., next.startTime);
        if (hits.size() > 1)
            if (const auto points = quantizedElasticPoints(item, next.startTime, hits, target, song)) next.elasticPoints = *points;
        moved.push_back(std::move(next));
    }
    std::set<ID> result;
    for (size_t position = 0; position < moved.size(); ++position) {
        auto item = moved[position];
        // A moved item never plays over the start of the next one.
        if (position + 1 < moved.size() && item.startTime + item.duration > moved[position + 1].startTime + 1e-6) {
            item = cropped(item, std::max(.01, moved[position + 1].startTime - item.startTime), song);
            item.fadeOut = std::max(item.fadeOut.value_or(0), std::min(settings.edgeFadeOut, item.duration / 4));
        }
        song.duration = std::max(song.duration, item.startTime + item.duration);
        result.insert(item.id);
        track->clips[ordered[position]] = std::move(item);
    }
    return result;
}
} // namespace catlive::audioQuantize
