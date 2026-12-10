#pragma once
#include "FloatingControlTests.h"
#include "AudioQuantize.h"
#include "AudioQuantizePanel.h"
// Mirrors Tests/Application/AudioQuantizeTests.swift.
namespace catlive::audioQuantizeTests {
using floatingControlTests::require;
inline std::vector<float> hits(const std::vector<double> &times, double rate = 44100, double length = 1.5) {
    std::vector<float> samples(size_t(length * rate), 0.f);
    uint32_t seed = 7;
    for (size_t index = 0; index < times.size(); ++index) {
        const auto first = size_t(times[index] * rate);
        const double pitch = 180.0 + double(index) * 40;
        for (size_t offset = 0; offset < size_t(.25 * rate) && first + offset < samples.size(); ++offset) {
            const double t = double(offset) / rate;
            seed = seed * 1664525u + 1013904223u;
            const double noise = double(int32_t(seed)) / double(std::numeric_limits<int32_t>::max()) * std::exp(-t * 90) * .4;
            samples[first + offset] += float((std::sin(2 * MathConstants<double>::pi * pitch * t) * .8 + noise) * std::exp(-t * 14));
        }
    }
    return samples;
}
inline bool approximately(double a, double b, double accuracy = .000001) { return std::abs(a - b) <= accuracy; }
inline jaras::Song song(const std::vector<std::pair<double, double>> &items, std::optional<double> loop = {}) {
    jaras::Song result;
    result.id = uuid();
    result.name = "Quantize";
    jaras::Track track;
    track.id = uuid();
    track.name = "Conga";
    track.role.id = "other";
    for (const auto &[start, duration] : items) {
        jaras::AudioClip clip;
        clip.id = uuid();
        clip.name = "Conga";
        clip.startTime = start;
        clip.duration = duration;
        clip.audioFile = jaras::AudioFile{"Audio/conga.wav", {}};
        clip.waveform.assign(400, .5);
        if (loop) { clip.loopStart = 0; clip.loopLength = *loop; }
        track.clips.push_back(clip);
        result.duration = std::max(result.duration, start + duration);
    }
    result.tracks = {track};
    return result;
}
inline std::vector<jaras::AudioClip> sorted(const jaras::Song &value) {
    auto clips = value.tracks.front().clips;
    std::sort(clips.begin(), clips.end(), [](const auto &a, const auto &b) { return a.startTime < b.startTime; });
    return clips;
}
inline audioQuantize::Settings eighths(double strength = 1) {
    audioQuantize::Settings settings;
    settings.grid.division = 8;
    settings.strength = strength;
    return settings;
}
inline double sourceAt(const jaras::AudioClip &item, const jaras::Song &value, double time) {
    const auto progress = audioQuantize::elasticSourceProgress(item, value, time);
    require(progress.has_value(), "The item has no source at the target");
    return *progress * ClipTempo(item, &value).unwarpedSourceLength * item.elasticSourceScale;
}
inline File wav(const File &directory, const std::vector<float> &samples, double rate) {
    const auto file = directory.getChildFile("Audio").getChildFile("conga.wav");
    file.getParentDirectory().createDirectory();
    file.deleteFile();
    WavAudioFormat format;
    auto stream = file.createOutputStream();
    std::unique_ptr<AudioFormatWriter> writer(format.createWriterFor(stream.get(), rate, 1, 24, {}, 0));
    require(bool(writer), "Cannot create the Quantize fixture");
    stream.release();
    AudioBuffer<float> pcm(1, int(samples.size()));
    std::copy(samples.begin(), samples.end(), pcm.getWritePointer(0));
    require(writer->writeFromAudioSampleBuffer(pcm, 0, pcm.getNumSamples()), "Cannot write the Quantize fixture");
    return file;
}

inline Component *descendant(Component &root, const String &id) {
    if (root.getComponentID() == id) return &root;
    for (auto *child : root.getChildren())
        if (auto *found = descendant(*child, id)) return found;
    return nullptr;
}
inline void snapshot(Component &component, const File &file) {
    file.deleteFile();
    const auto image = component.createComponentSnapshot(component.getLocalBounds());
    auto stream = file.createOutputStream();
    require(stream && PNGImageFormat().writeImageToStream(image, *stream), "Cannot capture the Quantize panel");
}
// An item at 1 s with hits 0.2, 0.98 and 1.53 s into its audio.
inline jaras::AudioClip hitsItem(jaras::Project &project, const File &folder) {
    const double rate = 48000;
    wav(folder, hits({.2, .98, 1.53}, rate, 2.5), rate);
    auto &grid = project.songs.front();
    grid.bpm = 120;
    auto &track = grid.tracks.front();
    track.name = "Conga";
    jaras::AudioClip clip;
    clip.id = uuid();
    clip.name = "Conga";
    clip.startTime = 1;
    clip.duration = 2.4;
    clip.audioFile = jaras::AudioFile{"Audio/conga.wav", {}};
    track.clips = {clip};
    return clip;
}
inline void openProject(Session &session, const jaras::Project &project, const File &folder) {
    session.inspection = true;
    session.audio.prepareOffline(48000);
    session.mediaDirectory = folder;
    session.restoreSnapshot(ProjectCodec::encode(project));
    session.audio.setOffline(true);
}

template <typename Test> void registerTests(const File &directory, Test &test) {
    test("Quantize detects every hit at its start", [] {
        const std::vector<double> times{.2, .55, .9, 1.12};
        const auto found = audioQuantize::onsets(audioQuantize::analyze(hits(times), 44100), .5, .06);
        require(found.size() == times.size(), "Every hit must be found once");
        for (size_t index = 0; index < times.size(); ++index) {
            require(approximately(found[index], times[index], .003), "A hit was found away from its start");
            require(found[index] <= times[index] + .0005, "The cut must not land after the attack");
        }
    });
    test("Quantize minimum gap keeps the first of close hits", [] {
        const auto found = audioQuantize::onsets(audioQuantize::analyze(hits({.3, .33, .8}), 44100), .6, .08);
        require(found.size() == 2 && approximately(found.front(), .3, .003), "Close hits must keep only the first");
    });
    test("Quantize grid follows the project tempo", [] {
        auto value = song({{0, 8}});
        value.duration = 8;
        const auto sections = audioQuantize::sections(value, 8);
        const double eighth = 30 / value.bpm;
        audioQuantize::Grid grid;
        grid.division = 8;
        require(approximately(audioQuantize::snap(eighth * 3 + .02, grid, sections), eighth * 3), "Snap must reach the nearest eighth");
        const auto lines = audioQuantize::lines(grid, sections, 0, eighth * 4);
        require(lines.size() == 5 && approximately(lines.back(), eighth * 4), "The grid lines must follow the tempo");
    });
    test("Quantize cuts before each transient and moves the pieces to the grid", [] {
        auto value = song({{0, 4}});
        const auto original = value.tracks.front().clips.front().id;
        const double eighth = 30 / value.bpm;
        const std::vector<double> transients{eighth * 2 + .013, eighth * 4 - .02, eighth * 5 + .04};
        const auto settings = eighths();
        std::map<ID, ID> sources;
        const auto pieces = audioQuantize::cutAtTransients(value, {original}, transients, settings, &sources);
        require(pieces.size() == 4 && sources.size() == 3, "Three cuts make four pieces");
        for (const auto &[piece, source] : sources) require(source == original, "Every piece comes from the cut item");
        auto clips = sorted(value);
        for (size_t index = 1; index < clips.size(); ++index) {
            require(approximately(clips[index].startTime + settings.preRoll, transients[index - 1]), "Cutting alone moves nothing");
            require(clips[index].fadeIn.value_or(0) > 0, "A new edge needs a short fade");
        }
        audioQuantize::quantize(value, pieces, transients, settings);
        clips = sorted(value);
        require(clips.size() == 4 && approximately(clips[0].startTime, 0), "The first piece stays");
        const double targets[] = {eighth * 2, eighth * 4, eighth * 5};
        for (size_t index = 1; index < clips.size(); ++index) {
            require(approximately(clips[index].startTime + settings.preRoll, targets[index - 1]), "A piece did not reach the grid");
            require(clips[index].elasticPoints.empty(), "One hit per piece needs no stretch");
        }
        require(approximately(clips[1].sourceOffset, transients[0] - settings.preRoll), "A piece must start with its own transient");
        for (size_t index = 1; index < clips.size(); ++index)
            require(clips[index - 1].startTime + clips[index - 1].duration <= clips[index].startTime + .000001, "Pieces must not overlap");
        require(approximately(clips.back().startTime + clips.back().duration, 4 + eighth * 5 - transients[2]), "The last piece keeps its end");
    });
    test("Quantize places the hits inside one item with elastic points", [] {
        auto value = song({{0, 4}});
        const auto id = value.tracks.front().clips.front().id;
        const double eighth = 30 / value.bpm;
        const std::vector<double> transients{eighth * 2 + .013, eighth * 4 - .02, eighth * 5 + .04};
        const auto result = audioQuantize::quantize(value, {id}, transients, eighths());
        require(result == std::set<ID>{id}, "Quantize returns the item");
        require(value.tracks.front().clips.size() == 1, "Quantize must not cut");
        const auto &item = value.tracks.front().clips.front();
        // It would move 13 ms earlier but already starts at zero, so every
        // hit, the first one too, is pinned to the grid by a point.
        require(approximately(item.startTime, 0) && jaras::elastic::valid(item.elasticPoints), "The item needs valid elastic points");
        const double targets[] = {eighth * 2, eighth * 4, eighth * 5};
        for (size_t index = 0; index < transients.size(); ++index)
            require(approximately(sourceAt(item, value, targets[index]), transients[index], .0005), "A hit does not sound on the grid");
    });
    test("Quantize crops a moved item at the next one keeping its elastic timing", [] {
        const double eighth = 30 / jaras::Song{}.bpm;
        auto value = song({{0, eighth * 8}, {eighth * 8, eighth * 4}});
        std::set<ID> ids;
        for (const auto &clip : value.tracks.front().clips) ids.insert(clip.id);
        // Early hits move the first item later, over the start of the second.
        const std::vector<double> transients{eighth - .03, eighth * 3 + .02, eighth * 8};
        audioQuantize::quantize(value, ids, transients, eighths());
        const auto clips = sorted(value);
        require(approximately(clips[0].startTime, .03), "The first item moves to its first hit");
        require(approximately(clips[0].startTime + clips[0].duration, clips[1].startTime), "The moved item ends where the next starts");
        require(jaras::elastic::valid(clips[0].elasticPoints), "Cropping keeps valid elastic points");
        require(approximately(sourceAt(clips[0], value, eighth * 3), transients[1], .0005), "Cropping changed the elastic timing");
        require(approximately(clips[1].startTime, eighth * 8), "The second item is already on the grid");
    });
    test("Quantize at half strength moves halfway", [] {
        auto value = song({{.1, 2}});
        const double eighth = 30 / value.bpm;
        audioQuantize::quantize(value, {value.tracks.front().clips.front().id}, {eighth + .04}, eighths(.5));
        require(approximately(value.tracks.front().clips.front().startTime, .08), "Half strength must move halfway");
    });
    test("Quantize accepts looped and elastic items", [] {
        auto value = song({{0, 3}}, 1.);
        value.tracks.front().clips.front().elasticPoints = {{.5, .5}};
        const auto selection = audioQuantize::select({value.tracks.front().clips.front().id}, value);
        require(selection.problem == audioQuantize::Problem::none && selection.items.size() == 1, "Looped and elastic items must be accepted");
    });
    test("Quantize finds the hit in every repetition of a looped source", [] {
        audioQuantize::Source source;
        source.sampleRate = 44100;
        source.analysis = audioQuantize::analyze(hits({.2}, 44100, 1), 44100);
        for (int index = 0; index < 3; ++index) source.spans.push_back({2. + index, 3. + index, 0, 1});
        const auto found = source.transients(.5, .06);
        require(found.size() == 3, "Every repetition holds the hit");
        const double expected[] = {2.2, 3.2, 4.2};
        for (size_t index = 0; index < found.size(); ++index) require(approximately(found[index], expected[index], .003), "A repetition's hit is misplaced");
    });
    test("Quantize rejects items on several tracks", [] {
        auto value = song({{0, 1}});
        auto other = value.tracks.front();
        other.id = uuid();
        other.clips.front().id = uuid();
        value.tracks.push_back(other);
        const auto selection = audioQuantize::select({value.tracks[0].clips[0].id, value.tracks[1].clips[0].id}, value);
        require(selection.problem == audioQuantize::Problem::severalTracks, "Items on two tracks must be rejected");
    });
    test("Quantize reads the item and its cut and quantize are single undo steps", [&] {
        const auto folder = directory.getNonexistentChildFile("audio-quantize", "", false);
        folder.createDirectory();
        const std::vector<double> times{.2, .98, 1.53};
        // The panel reads the source and finds the transients on the timeline.
        auto project = floatingControlTests::fixture();
        const auto clip = hitsItem(project, folder);
        const auto source = audioQuantize::read(clip.id, ClipTempo(clip, &project.songs.front()).spans,
                                                folder.getChildFile("Audio").getChildFile("conga.wav"), {});
        const auto transients = source.transients(.5, .07);
        require(transients.size() == times.size(), "The item's transients must be found");
        for (size_t index = 0; index < times.size(); ++index)
            require(approximately(transients[index], 1 + times[index], .003), "A transient is away from its hit on the timeline");
        Session session;
        openProject(session, project, folder);
        const auto pieces = session.cutAudioItemsAtTransients({clip.id}, transients, eighths());
        require(pieces.size() == 4 && session.song()->tracks.front().clips.size() == 4, "The cut must make four pieces");
        session.undo();
        require(session.song()->tracks.front().clips.size() == 1, "One Undo must restore the uncut item");
        const auto moved = session.quantizeAudioItems({clip.id}, transients, eighths());
        require(moved == std::set<ID>{clip.id}, "Quantize returns the item");
        const auto &item = session.song()->tracks.front().clips.front();
        require(approximately(item.startTime, 1 + .25 - .2) && !item.elasticPoints.empty(), "The item must move by its first hit and stretch");
        session.undo();
        const auto &restored = session.song()->tracks.front().clips.front();
        require(approximately(restored.startTime, 1) && restored.elasticPoints.empty(), "One Undo must restore the item");
    });
    test("Quantize panel reads the selected item, shows its hits and quantizes it", [&] {
        const auto folder = directory.getNonexistentChildFile("audio-quantize-panel", "", false);
        folder.createDirectory();
        auto project = floatingControlTests::fixture();
        const auto clip = hitsItem(project, folder);
        Session session;
        openProject(session, project, folder);
        Appearance appearance(folder.getChildFile("appearance.json"));
        std::set<ID> selection{clip.id}, chosen;
        String failure;
        AudioQuantizePanel panel(session, appearance, [&] { return selection; },
            [&](const std::set<ID> &ids) { chosen = ids; selection = ids; }, [&](String message) { failure = message; });
        panel.toggleDock = [] {};
        panel.setSize(1000, 300);
        panel.addToDesktop(ComponentPeer::windowIsTemporary);
        panel.setVisible(true);
        auto *apply = dynamic_cast<Button *>(descendant(panel, "audio-quantize-apply"));
        auto *canvas = descendant(panel, "audio-quantize-canvas");
        require(apply != nullptr && canvas != nullptr, "Missing the Quantize button or canvas");
        require(!apply->isEnabled(), "Quantize must wait for the audio");
        const auto ready = [&] {
            const auto deadline = Time::getMillisecondCounterHiRes() + 15000;
            while (!(apply->isEnabled() && canvas->isVisible()) && Time::getMillisecondCounterHiRes() < deadline)
                floatingControlTests::pump();
            return apply->isEnabled() && canvas->isVisible();
        };
        require(ready(), "The panel did not find the item's transients");
        snapshot(panel, directory.getChildFile("audio-quantize-panel.png"));
        apply->onClick();
        require(failure.isEmpty(), failure.toRawUTF8());
        require(chosen == std::set<ID>{clip.id}, "Quantize must keep the item selected");
        const auto &item = session.song()->tracks.front().clips.front();
        require(approximately(item.startTime, 1.05, .004) && !item.elasticPoints.empty(),
                "The panel's Quantize did not move the item to the grid");
        // The panel reads the moved item again and finds its hits on the grid.
        const auto reload = Time::getMillisecondCounterHiRes() + 2000;
        while (canvas->isVisible() && Time::getMillisecondCounterHiRes() < reload) floatingControlTests::pump();
        require(ready(), "The panel did not read the quantized item");
        snapshot(panel, directory.getChildFile("audio-quantize-applied.png"));
    });
}
} // namespace catlive::audioQuantizeTests
