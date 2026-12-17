#include "MappingView.h"
#include "BridgeValue.h"
#include <algorithm>
#include <set>
#include <stdexcept>

namespace bronze
{
namespace
{
    int projectInteger(const juce::var& data, const char* key, int low, int high)
    {
        const auto value = data.getProperty(key, {});
        const auto number = static_cast<int>(value);
        if (!value.isInt() || number < low || number > high)
            throw std::runtime_error("O arquivo .Bz contém um valor de zona inválido.");
        return number;
    }

    const juce::Array<juce::var>& projectArray(const juce::var& data, int maxSize = 128)
    {
        if (const auto* array = data.getArray(); array != nullptr && array->size() <= maxSize)
            return *array;
        throw std::runtime_error("O arquivo .Bz contém uma lista de zonas inválida.");
    }

    juce::var layersAsJson(const std::vector<VelocityLayer>& layers)
    {
        juce::Array<juce::var> rows;
        for (const auto& layer : layers)
            rows.add(record({ {"velocity", layer.trigger}, {"low", layer.low}, {"high", layer.high} }));
        return juce::var(rows);
    }

    std::vector<VelocityLayer> projectLayers(const juce::var& data)
    {
        std::vector<VelocityLayer> layers;
        for (const auto& row : projectArray(data))
            layers.push_back({ projectInteger(row, "velocity", 1, 127),
                projectInteger(row, "low", 1, 127), projectInteger(row, "high", 1, 127) });
        if (!validLayers(layers))
            throw std::runtime_error("O arquivo .Bz contém faixas de velocity inválidas.");
        return layers;
    }

    bool splitLayer(std::vector<VelocityLayer>& layers, int velocity)
    {
        auto layer = std::find_if(layers.begin(), layers.end(),
            [velocity](const auto& entry) { return velocity > entry.low && velocity <= entry.high; });
        if (layer == layers.end())
            return false;
        auto upper = *layer;
        upper.low = velocity;
        layer->high = velocity - 1;
        if (layer->trigger >= velocity)
            layer->trigger = (layer->low + layer->high) / 2;
        else
            upper.trigger = (upper.low + upper.high) / 2;
        layers.insert(std::next(layer), upper);
        return true;
    }

    std::optional<int> moveBoundary(std::vector<VelocityLayer>& layers, int previous, int velocity, bool merge)
    {
        auto upper = std::find_if(std::next(layers.begin()), layers.end(),
            [previous](const auto& entry) { return entry.low == previous; });
        if (upper == layers.end())
            return {};
        auto& lower = *std::prev(upper);
        if (merge || (upper->high < 127 && velocity >= upper->high + 1))
        {
            lower.high = upper->high;
            const int trigger = lower.trigger;
            layers.erase(upper);
            return trigger;
        }
        if (lower.low > 1 && velocity <= lower.low)
        {
            upper->low = lower.low;
            const int trigger = upper->trigger;
            layers.erase(std::prev(upper));
            return trigger;
        }
        const int boundary = juce::jlimit(lower.low + 1, upper->high, velocity);
        lower.high = boundary - 1;
        upper->low = boundary;
        lower.trigger = juce::jlimit(lower.low, lower.high, lower.trigger);
        upper->trigger = juce::jlimit(upper->low, upper->high, upper->trigger);
        return upper->trigger;
    }

    int mappedZoneIndex(const std::vector<KeyZone>& mapped, const juce::var& reference)
    {
        const auto index = reference.getProperty("index", {});
        const int position = static_cast<int>(index);
        if (!index.isInt() || position < 0 || position >= static_cast<int>(mapped.size()))
            throw std::runtime_error("Selecione uma zona válida no mapa importado.");
        const auto& zone = mapped[static_cast<size_t>(position)];
        const auto& layer = zone.layers.front();
        if (reference.getProperty("note", {}) != juce::var(zone.root)
            || reference.getProperty("keyLow", {}) != juce::var(zone.low)
            || reference.getProperty("keyHigh", {}) != juce::var(zone.high)
            || reference.getProperty("velocityLow", {}) != juce::var(layer.low)
            || reference.getProperty("velocityHigh", {}) != juce::var(layer.high))
            throw std::runtime_error("A zona mudou. Selecione a zona novamente.");
        return position;
    }

    bool resizeMappedZone(std::vector<KeyZone>& mapped, int index, bool keys, bool lowerEdge, int requested)
    {
        // Use exclusive upper edges so adjacent zones share the same boundary.
        const auto range = [&](int i, bool byKey)
        {
            const auto& zone = mapped[static_cast<size_t>(i)];
            const auto& layer = zone.layers.front();
            return byKey ? std::pair { zone.low, zone.high + 1 } : std::pair { layer.low, layer.high + 1 };
        };
        const int count = static_cast<int>(mapped.size());
        const auto shape = range(index, !keys);
        const auto [low, high] = range(index, keys);
        const int oldEdge = lowerEdge ? low : high;
        int adjacent = -1;
        for (int i = 0; i < count; ++i)
        {
            if (i == index || range(i, !keys) != shape)
                continue;
            const auto [otherLow, otherHigh] = range(i, keys);
            if ((lowerEdge ? otherHigh : otherLow) != oldEdge)
                continue;
            if (adjacent >= 0)
            {
                adjacent = -1;
                break;
            }
            adjacent = i;
        }

        const auto limits = [&](int current, bool movingLow, int ignored)
        {
            const auto [start, end] = range(current, keys);
            const auto [acrossLow, acrossHigh] = range(current, !keys);
            int minimum = movingLow ? (keys ? 0 : 1) : start + 1;
            int maximum = movingLow ? end - 1 : 128;
            for (int i = 0; i < count; ++i)
            {
                if (i == current || i == ignored)
                    continue;
                const auto [otherAcrossLow, otherAcrossHigh] = range(i, !keys);
                if (otherAcrossHigh <= acrossLow || otherAcrossLow >= acrossHigh)
                    continue;
                const auto [otherStart, otherEnd] = range(i, keys);
                // Imported overlaps can remain, but a resize can't enlarge them.
                if (movingLow && otherStart < start)
                    minimum = std::max(minimum, std::min(start, otherEnd));
                if (!movingLow && otherEnd > end)
                    maximum = std::min(maximum, std::max(end, otherStart));
            }
            return std::pair { minimum, maximum };
        };
        auto [minimum, maximum] = limits(index, lowerEdge, adjacent);
        if (adjacent >= 0)
        {
            const auto [nextMinimum, nextMaximum] = limits(adjacent, !lowerEdge, index);
            minimum = std::max(minimum, nextMinimum);
            maximum = std::min(maximum, nextMaximum);
        }
        const int edge = std::clamp(requested, minimum, maximum);
        if (edge == oldEdge)
            return false;

        const auto resize = [&](int i, bool moveLow)
        {
            auto& zone = mapped[static_cast<size_t>(i)];
            if (keys)
                (moveLow ? zone.low : zone.high) = moveLow ? edge : edge - 1;
            else
            {
                auto& layer = zone.layers.front();
                const bool triggerAtTop = layer.trigger == layer.high;
                (moveLow ? layer.low : layer.high) = moveLow ? edge : edge - 1;
                layer.trigger = triggerAtTop ? layer.high : std::clamp(layer.trigger, layer.low, layer.high);
            }
        };
        resize(index, lowerEdge);
        if (adjacent >= 0)
            resize(adjacent, !lowerEdge);
        return true;
    }
}

juce::var MappingView::saveProject(const Settings& config) const
{
    juce::Array<juce::var> notes, overrides, ranges, mappedZones;
    if (config.markedNotes)
        for (const int note : *config.markedNotes)
            notes.add(note);
    for (const auto& [note, layers] : config.individualLayers)
        overrides.add(record({ {"note", note}, {"layers", layersAsJson(layers)} }));
    for (const auto& [note, range] : config.keyRanges)
        ranges.add(record({ {"note", note}, {"low", range.first}, {"high", range.second} }));
    if (config.explicitZones)
        for (const auto& zone : *config.explicitZones)
        {
            const auto& layer = zone.layers.front();
            mappedZones.add(record({ {"note", zone.root}, {"keyLow", zone.low}, {"keyHigh", zone.high},
                {"velocity", layer.trigger}, {"velocityLow", layer.low}, {"velocityHigh", layer.high} }));
        }
    auto saved = record({ {"low", config.low}, {"high", config.high}, {"step", config.step},
        {"notes", config.markedNotes ? juce::var(notes) : juce::var{}}, {"layers", layersAsJson(config.layers)},
        {"overrides", overrides}, {"ranges", ranges} });
    if (config.explicitZones)
        saved.getDynamicObject()->setProperty("mappedZones", mappedZones);
    return saved;
}

Settings MappingView::loadProject(const juce::var& data)
{
    Settings next;
    next.low = projectInteger(data, "low", 0, 127);
    next.high = projectInteger(data, "high", next.low, 127);
    next.step = projectInteger(data, "step", 1, 127);
    next.layers = projectLayers(data.getProperty("layers", {}));
    const auto notes = data.getProperty("notes", {});
    if (!notes.isVoid())
    {
        next.markedNotes.emplace();
        for (const auto& note : projectArray(notes))
        {
            const int value = static_cast<int>(note);
            if (!note.isInt() || value < 0 || value > 127)
                throw std::runtime_error("O arquivo .Bz contém notas MIDI inválidas.");
            next.markedNotes->push_back(value);
        }
        std::sort(next.markedNotes->begin(), next.markedNotes->end());
        if (std::adjacent_find(next.markedNotes->begin(), next.markedNotes->end()) != next.markedNotes->end())
            throw std::runtime_error("O arquivo .Bz contém notas duplicadas.");
    }
    for (const auto& row : projectArray(data.getProperty("overrides", {})))
    {
        const int note = projectInteger(row, "note", 0, 127);
        if (!next.individualLayers.emplace(note, projectLayers(row.getProperty("layers", {}))).second)
            throw std::runtime_error("O arquivo .Bz contém zonas duplicadas.");
    }
    for (const auto& row : projectArray(data.getProperty("ranges", {})))
    {
        const int note = projectInteger(row, "note", 0, 127);
        const std::pair<int, int> range { projectInteger(row, "low", 0, note), projectInteger(row, "high", note, 127) };
        if (!next.keyRanges.emplace(note, range).second)
            throw std::runtime_error("O arquivo .Bz contém limites duplicados.");
    }
    if (data.hasProperty("mappedZones"))
    {
        auto& mapped = next.explicitZones.emplace();
        for (const auto& row : projectArray(data.getProperty("mappedZones", {}), static_cast<int>(maxExplicitZones)))
        {
            const int note = projectInteger(row, "note", 0, 127);
            const int keyLow = projectInteger(row, "keyLow", 0, 127);
            const int keyHigh = projectInteger(row, "keyHigh", keyLow, 127);
            const int velocityLow = projectInteger(row, "velocityLow", 1, 127);
            const int velocityHigh = projectInteger(row, "velocityHigh", velocityLow, 127);
            const int velocity = projectInteger(row, "velocity", velocityLow, velocityHigh);
            mapped.push_back({ note, keyLow, keyHigh, { { velocity, velocityLow, velocityHigh } } });
        }
    }
    (void) makeZones(next);
    settings = next;
    if (defaultLayersChanged)
        defaultLayersChanged(settings.layers);
    rebuild();
    message("Mapa .Bz importado.");
    return next;
}

void MappingView::importNkiMap(std::vector<KeyZone> imported)
{
    Settings next;
    next.step = settings.step;
    next.layers = settings.layers;
    next.low = 127;
    next.high = 0;
    for (const auto& zone : imported)
    {
        next.low = std::min({ next.low, zone.root, zone.low });
        next.high = std::max({ next.high, zone.root, zone.high });
    }
    next.explicitZones = std::move(imported);
    (void) makeZones(next);
    settings = std::move(next);
    scope.setSelectedId(1, juce::dontSendNotification);
    if (rangeChanged)
        rangeChanged(settings.low, settings.high);
    rebuild();
    message(juce::String(static_cast<int>(zones.size())) + " zonas importadas do NKI.");
}

juce::var MappingView::bridgeRequest(const juce::String& command, const juce::var& args)
{
    if (settings.explicitZones && command.isNotEmpty()
        && command != "audition" && command != "select" && command != "fill"
        && command != "mappedEdge" && command != "mark" && command != "markRange")
        throw std::runtime_error("Arraste as bordas da zona para editar o mapa importado.");
    const int note = std::clamp(static_cast<int>(args.getProperty("note", root())), 0, 127);
    const int velocity = std::clamp(static_cast<int>(args.getProperty("velocity", selectedVelocity)), 1, 127);
    const auto zoneIndex = std::find_if(zones.begin(), zones.end(), [&](const auto& zone) { return zone.root == note; });
    bool changed = false;

    if (command == "mark")
        toggleMark(note);
    else if (command == "markRange")
    {
        const int end = juce::jlimit(0, 127, static_cast<int>(args.getProperty("end", note)));
        markRange(note, end, static_cast<bool>(args.getProperty("marked", true)));
    }
    else if (command == "fill")
    {
        if (static_cast<bool>(args.getProperty("empty", false)))
            settings.markedNotes.emplace();
        else
            settings.markedNotes.reset();
        settings.keyRanges.clear();
        settings.explicitZones.reset();
        rebuild();
    }
    else if (command == "scope")
    {
        scope.setSelectedId(static_cast<bool>(args.getProperty("custom", false)) && !zones.empty() ? 2 : 1,
                            juce::dontSendNotification);
        refreshEditor();
    }
    else if (command == "select")
    {
        if (zoneIndex != zones.end())
            rootNote.setSelectedId(note + 1, juce::dontSendNotification);
        selectedVelocity = velocity;
        refreshEditor();
    }
    else if (command == "mappedEdge")
    {
        const auto side = args.getProperty("side", {}).toString();
        const auto edge = args.getProperty("edge", {});
        const bool keys = side == "left" || side == "right";
        const bool lowerEdge = side == "left" || side == "bottom";
        if (!settings.explicitZones || !edge.isInt() || (!keys && side != "top" && side != "bottom"))
            throw std::runtime_error("Selecione uma borda válida no mapa importado.");
        auto& mapped = *settings.explicitZones;
        const int position = mappedZoneIndex(mapped, args);
        auto& zone = mapped[static_cast<size_t>(position)];
        changed = resizeMappedZone(mapped, position, keys, lowerEdge, static_cast<int>(edge));
        if (changed)
        {
            selectedVelocity = zone.layers.front().trigger;
            const int low = std::min(settings.low, zone.low);
            const int high = std::max(settings.high, zone.high);
            if (low != settings.low || high != settings.high)
            {
                settings.low = low;
                settings.high = high;
                if (rangeChanged)
                    rangeChanged(low, high);
            }
        }
    }
    else if (command == "edit")
    {
        const auto op = args.getProperty("op", "").toString();
        if (op == "add")
            add(velocity);
        else if (op == "remove")
            remove();
        else if (op == "reset")
            resetToDefault();
        else if (op == "apply")
        {
            triggerNote.setText(juce::String(velocity), false);
            minimum.setText(args.getProperty("low", 1).toString(), false);
            maximum.setText(args.getProperty("high", 127).toString(), false);
            apply();
        }
    }
    else if (command == "edge" && zoneIndex != zones.end())
    {
        const auto position = static_cast<size_t>(std::distance(zones.begin(), zoneIndex));
        const auto target = static_cast<int>(args.getProperty("edge", note));
        auto zone = *zoneIndex;
        const auto side = args.getProperty("side", "").toString();
        if (side == "left")
        {
            const auto* previous = position > 0 ? &zones[position - 1] : nullptr;
            const int minimumKey = previous != nullptr ? previous->high + 1 : settings.low;
            zone.low = juce::jlimit(minimumKey, zone.root, target);
            if (previous != nullptr && zone.low > zoneIndex->low)
            {
                // Older maps can contain a range clipped by its neighbour during import.
                const auto saved = settings.keyRanges.find(previous->root);
                const int storedHigh = saved == settings.keyRanges.end() ? (previous->root + zone.root) / 2
                    : saved->second.second;
                if (storedHigh > previous->high)
                    settings.keyRanges[previous->root] = { previous->low, previous->high };
            }
        }
        else if (side == "right")
        {
            const int maximumKey = position + 1 < zones.size() ? zones[position + 1].low - 1 : settings.high;
            zone.high = juce::jlimit(zone.root, maximumKey, target);
        }
        if (zone.low != zoneIndex->low || zone.high != zoneIndex->high)
        {
            settings.keyRanges[zone.root] = { zone.low, zone.high };
            changed = true;
        }
    }
    else if (command == "velocityGroup")
    {
        const auto targets = args.getProperty("targets", {});
        const bool absolute = static_cast<bool>(args.getProperty("absolute", false));
        const int splitVelocity = juce::jlimit(1, 128, static_cast<int>(args.getProperty("velocity", 1)));
        std::map<int, std::set<int>> selected;
        if (const auto* rows = targets.getArray())
            for (const auto& row : *rows)
            {
                const int rootNote = static_cast<int>(row.getProperty("note", -1));
                const int edge = static_cast<int>(row.getProperty("previous", 0));
                if (rootNote >= 0 && rootNote <= 127 && edge > 1 && edge <= 128)
                    selected[rootNote].insert(edge);
            }

        int minimum = -126, maximum = 126;
        for (const auto& zone : zones)
        {
            const auto found = selected.find(zone.root);
            if (absolute || found == selected.end())
                continue;
            const auto& edges = found->second;
            for (const auto& layer : zone.layers)
            {
                const bool moveLow = edges.contains(layer.low);
                const bool moveHigh = layer.high < 127 && edges.contains(layer.high + 1);
                const int width = layer.high + 1 - layer.low;
                if (moveLow && !moveHigh) maximum = std::min(maximum, width);
                if (!moveLow && moveHigh) minimum = std::max(minimum, -width);
            }
        }
        const int delta = juce::jlimit(minimum, maximum, static_cast<int>(args.getProperty("delta", 0)));
        for (const auto& zone : zones)
        {
            const auto found = selected.find(zone.root);
            if (found == selected.end())
                continue;
            const auto& edges = found->second;
            auto layers = zone.layers;
            bool updated = false;
            if (absolute)
            {
                if (edges.size() != 1)
                    continue;
                const int previous = *edges.begin();
                updated = previous == 128 ? splitLayer(layers, splitVelocity)
                    : moveBoundary(layers, previous, splitVelocity, false).has_value();
            }
            else
            {
                if (delta != 0 && std::any_of(layers.begin(), layers.end(), [&](const auto& layer)
                    { return edges.contains(layer.low); }))
                {
                    for (auto& layer : layers)
                    {
                        if (edges.contains(layer.low)) layer.low += delta;
                        if (layer.high < 127 && edges.contains(layer.high + 1)) layer.high += delta;
                        if (layer.low <= layer.high)
                            layer.trigger = juce::jlimit(layer.low, layer.high, layer.trigger);
                    }
                    std::erase_if(layers, [](const auto& layer) { return layer.low > layer.high; });
                    updated = true;
                }
                if (edges.contains(128))
                    updated = splitLayer(layers, splitVelocity) || updated;
            }
            if (updated && validLayers(layers))
            {
                settings.individualLayers[zone.root] = std::move(layers);
                changed = true;
            }
        }
        if (changed)
            selectedVelocity = velocity;
    }
    else if ((command == "split" || command == "boundary" || command == "merge") && zoneIndex != zones.end())
    {
        auto layers = zoneIndex->layers;
        std::optional<int> selectedTrigger;
        if (command == "split")
        {
            if (splitLayer(layers, velocity))
                selectedTrigger = velocity;
        }
        else
            selectedTrigger = moveBoundary(layers, static_cast<int>(args.getProperty("previous", 0)),
                                           velocity, command == "merge");
        if (selectedTrigger && validLayers(layers))
        {
            changed = true;
            scope.setSelectedId(2, juce::dontSendNotification);
            settings.individualLayers[note] = std::move(layers);
            selectedVelocity = *selectedTrigger;
        }
    }
    else if (command == "audition" && audition)
    {
        const int volume = juce::jlimit(0, 127, static_cast<int>(args.getProperty("velocity", 0)));
        const auto error = audition(note, volume);
        if (error.isNotEmpty())
            message(error);
        return error;
    }

    if (changed)
    {
        rebuild(note);
        message(juce::String::fromUTF8("Mapa atualizado para a próxima captura."));
    }

    juce::Array<juce::var> allZones;
    for (size_t i = 0; i < zones.size(); ++i)
    {
        const auto& zone = zones[i];
        allZones.add(record({ {"index", static_cast<int>(i)}, {"note", zone.root}, {"name", noteName(zone.root)},
                              {"low", zone.low}, {"high", zone.high}, {"layers", layersAsJson(zone.layers)},
                              {"custom", settings.individualLayers.contains(zone.root)} }));
    }

    return record({ {"zones", allZones}, {"root", root()}, {"custom", customScope()},
                    {"low", settings.low}, {"high", settings.high}, {"status", status.getText()},
                    {"explicit", settings.explicitZones.has_value()},
                    {"layers", layersAsJson(currentLayers())}, {"selected", selectedIndex()},
                    {"selectedVelocity", selectedVelocity} });
}
}
