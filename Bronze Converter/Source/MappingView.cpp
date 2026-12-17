#include "MappingView.h"
#include <algorithm>
#include <iterator>
#include <stdexcept>

namespace bronze
{
namespace
{
const juce::Colour ink(0xfff6ebe2), muted(0xffbdb0b3), bronze(0xffe3a36d), teal(0xff8dd4af),
                   graphSurface(0xff19171d), guide(0xff3d3740), rail(0xff252129);

bool blackKey(int note)
{
    switch ((note + 12) % 12)
    {
        case 1: case 3: case 6: case 8: case 10: return true;
        default: return false;
    }
}

bool markMappedKeys(std::vector<KeyZone>& zones, int low, int high, bool marked)
{
    if (!marked)
        return std::erase_if(zones, [=](const auto& zone) { return low <= zone.root && zone.root <= high; }) > 0;

    std::array<bool, 128> addedRoots {};
    std::fill(addedRoots.begin() + low, addedRoots.begin() + high + 1, true);
    for (const auto& zone : zones)
        addedRoots[static_cast<size_t>(zone.root)] = false;
    if (std::none_of(addedRoots.begin(), addedRoots.end(), [](bool added) { return added; }))
        return false;

    std::vector<KeyZone> next;
    next.reserve(zones.size());
    const auto append = [&](int root, int first, int last, const std::vector<VelocityLayer>& layers)
    {
        if (next.size() >= maxExplicitZones)
            throw std::runtime_error("O mapa atingiu o limite de zonas.");
        next.push_back({ root, first, last, layers });
    };
    // Keep the original ranges and layers on either side of each newly marked key.
    for (const auto& zone : zones)
    {
        int first = zone.low;
        for (int key = std::max(zone.low, low); key <= std::min(zone.high, high); ++key)
        {
            if (!addedRoots[static_cast<size_t>(key)])
                continue;
            if (first < key)
                append(zone.root, first, key - 1, zone.layers);
            first = key + 1;
        }
        if (first <= zone.high)
            append(zone.root, first, zone.high, zone.layers);
    }
    const std::vector<VelocityLayer> layer { VelocityLayer {} };
    for (int key = low; key <= high; ++key)
        if (addedRoots[static_cast<size_t>(key)])
            append(key, key, key, layer);
    zones = std::move(next);
    return true;
}
}

MappingView::MappingView()
{
    for (auto* component : std::initializer_list<juce::Component*> {
             &scope, &rootNote, &viewRange, &triggerNote, &minimum, &maximum, &status,
             &applyButton, &addButton, &removeButton, &resetButton, &fillKeys, &clearKeys })
        addAndMakeVisible(component);

    scope.addItem(juce::String::fromUTF8("Padrão global"), 1);
    scope.addItem("Zona selecionada", 2);
    scope.setTitle("Escopo das camadas");
    scope.setSelectedId(1);
    rootNote.setTitle("Nota raiz da zona");
    viewRange.addItem("88 teclas", 1);
    viewRange.addItem("Faixa de captura", 2);
    viewRange.setSelectedId(1);
    viewRange.setTitle(juce::String::fromUTF8("Visualização do teclado"));
    viewRange.onChange = [this] { repaint(); };
    status.setColour(juce::Label::textColourId, muted);
    status.setText(juce::String::fromUTF8("Clique esquerdo marca a tecla  ·  Clique direito toca a nota"),
                   juce::dontSendNotification);
    triggerNote.setTitle("Velocity de captura da camada");
    minimum.setTitle("Velocity inicial da camada");
    maximum.setTitle("Velocity final da camada");
    for (auto* editor : { &triggerNote, &minimum, &maximum })
    {
        editor->setInputRestrictions(3, "0123456789");
        editor->onReturnKey = [this] { apply(); };
    }
    resetButton.setButtonText(juce::String::fromUTF8("Usar padrão"));
    addButton.setColour(juce::TextButton::buttonColourId, bronze);
    addButton.setColour(juce::TextButton::textColourOffId, juce::Colour(0xff221611));

    scope.onChange = rootNote.onChange = [this] { refreshEditor(); };
    applyButton.onClick = [this] { apply(); };
    addButton.onClick = [this]
    {
        int velocity = readVelocity(triggerNote);
        if (velocity == 0)
        {
            message("Digite uma velocity de captura entre 1 e 127 para adicionar.");
            return;
        }
        const auto& layer = currentLayers()[static_cast<size_t>(selectedIndex())];
        if (velocity == layer.trigger)
        {
            const int below = layer.trigger - layer.low;
            const int above = layer.high - layer.trigger;
            if (below + above == 0)
            {
                message(juce::String::fromUTF8("Escolha outra faixa da grade para adicionar uma camada."));
                return;
            }
            velocity += below > above ? -(below + 1) / 2 : (above + 1) / 2;
        }
        add(velocity);
    };
    removeButton.onClick = [this] { remove(); };
    resetButton.onClick = [this] { resetToDefault(); };
    fillKeys.onClick = [this]
    {
        settings.markedNotes.reset();
        settings.keyRanges.clear();
        settings.explicitZones.reset();
        rebuild();
        message("Notas marcadas pelo passo MIDI.");
    };
    clearKeys.onClick = [this]
    {
        settings.markedNotes.emplace();
        settings.keyRanges.clear();
        settings.explicitZones.reset();
        rebuild();
        message("Marque a primeira nota no teclado.");
    };
    settings.markedNotes.emplace();
    rebuild();
}

void MappingView::setRange(int low, int high, int step)
{
    if (settings.low == low && settings.high == high && settings.step == step)
        return;
    settings.low = low;
    settings.high = high;
    settings.step = step;
    settings.keyRanges.clear();
    rebuild();
}

void MappingView::setDefaultLayers(std::vector<VelocityLayer> layers)
{
    if (layers.size() == settings.layers.size()
        && std::equal(layers.begin(), layers.end(), settings.layers.begin(),
            [](const auto& a, const auto& b) { return a.trigger == b.trigger; }))
        return;
    settings.layers = std::move(layers);
    rebuild();
}

void MappingView::copyLayersTo(Settings& target) const
{
    target.layers = settings.layers;
    target.individualLayers = settings.individualLayers;
    target.markedNotes = settings.markedNotes;
    target.keyRanges = settings.keyRanges;
    target.explicitZones = settings.explicitZones;
}

void MappingView::rebuild(int preferredNote)
{
    const int oldRoot = preferredNote < 0 ? root() : preferredNote;
    zones = makeZones(settings);
    rootNote.clear(juce::dontSendNotification);
    std::array<bool, 128> addedRoots {};
    for (const auto& zone : zones)
    {
        auto& added = addedRoots[static_cast<size_t>(zone.root)];
        if (added)
            continue;
        added = true;
        const auto label = noteName(zone.root) + "  (" + juce::String(zone.low) + "-"
                         + juce::String(zone.high) + ")";
        rootNote.addItem(label, zone.root + 1);
    }
    const bool hasZones = !zones.empty();
    rootNote.setEnabled(hasZones);
    scope.setEnabled(hasZones && !settings.explicitZones);
    clearKeys.setEnabled(hasZones);
    if (hasZones)
    {
        int choice = zones.front().root;
        if (oldRoot >= 0 && oldRoot <= 127 && addedRoots[static_cast<size_t>(oldRoot)])
            choice = oldRoot;
        else if (const auto* previousZone = zoneForNote(oldRoot))
            choice = previousZone->root;
        rootNote.setSelectedId(choice + 1, juce::dontSendNotification);
    }
    else
    {
        scope.setSelectedId(1, juce::dontSendNotification);
    }
    refreshEditor();
}

void MappingView::toggleMark(int note)
{
    const bool marked = std::none_of(zones.begin(), zones.end(), [note](const auto& zone) { return zone.root == note; });
    markRange(note, note, marked);
}

void MappingView::markRange(int first, int last, bool marked)
{
    const auto [low, high] = std::minmax(first, last);
    if (low < 0 || high > 127)
        return;
    if (settings.explicitZones)
    {
        if (markMappedKeys(*settings.explicitZones, low, high, marked))
        {
            if (settings.explicitZones->empty())
                settings.markedNotes.emplace();
            finishMarking(first, last, marked);
        }
        return;
    }
    if (!settings.markedNotes)
    {
        settings.markedNotes.emplace();
        for (const auto& zone : zones)
            settings.markedNotes->push_back(zone.root);
    }

    auto& notes = *settings.markedNotes;
    bool changed = false;
    for (int note = low; note <= high; ++note)
    {
        const auto found = std::lower_bound(notes.begin(), notes.end(), note);
        const bool present = found != notes.end() && *found == note;
        if (present == marked)
            continue;
        settings.individualLayers.erase(note);
        if (marked)
        {
            notes.insert(found, note);
            if (settings.layers.size() > 1)
                settings.individualLayers[note] = { VelocityLayer {} };
        }
        else
            notes.erase(found);
        changed = true;
    }
    if (!changed)
        return;

    // Os limites ajustados nas bordas continuam valendo: só saem os das notas
    // desmarcadas, e uma nota nova dentro de uma zona limitada corta essa zona
    // apenas até a nota nova.
    for (auto range = settings.keyRanges.begin(); range != settings.keyRanges.end();)
    {
        const int rootKey = range->first;
        if (!std::binary_search(notes.begin(), notes.end(), rootKey))
        {
            range = settings.keyRanges.erase(range);
            continue;
        }
        if (marked)
        {
            auto& [rangeLow, rangeHigh] = range->second;
            for (int note = low; note <= high; ++note)
            {
                if (note > rootKey && note <= rangeHigh)
                    rangeHigh = note - 1;
                else if (note < rootKey && note >= rangeLow)
                    rangeLow = note + 1;
            }
        }
        ++range;
    }
    finishMarking(first, last, marked);
}

void MappingView::finishMarking(int first, int last, bool marked)
{
    const auto [low, high] = std::minmax(first, last);
    if (marked && (low < settings.low || high > settings.high))
    {
        settings.low = std::min(settings.low, low);
        settings.high = std::max(settings.high, high);
        if (rangeChanged)
            rangeChanged(settings.low, settings.high);
    }
    rebuild(last);
    if (first == last)
        message(noteName(first) + (marked ? " marcada para a captura." : " desmarcada."));
    else
        message(noteName(low) + " a " + noteName(high) + (marked ? " marcadas para a captura." : " desmarcadas."));
}

void MappingView::refreshEditor()
{
    const auto& layers = currentLayers();
    const auto& layer = layers[static_cast<size_t>(selectedIndex())];
    triggerNote.setText(juce::String(layer.trigger), false);
    minimum.setText(juce::String(layer.low), false);
    maximum.setText(juce::String(layer.high), false);
    const bool editable = !settings.explicitZones;
    triggerNote.setEnabled(editable);
    applyButton.setEnabled(editable);
    addButton.setEnabled(editable);
    minimum.setEnabled(editable && layer.low > 1);
    maximum.setEnabled(editable && layer.high < 127);
    removeButton.setEnabled(editable && layers.size() > 1);
    resetButton.setEnabled(editable && customScope() && settings.individualLayers.contains(root()));
    repaint();
}

void MappingView::apply()
{
    auto layers = currentLayers();
    const int index = selectedIndex();
    const int trigger = readVelocity(triggerNote);
    const int low = readVelocity(minimum);
    const int high = readVelocity(maximum);
    if (trigger == 0 || low == 0 || high == 0)
    {
        message("Use valores de 1 a 127 para a velocity e os limites.");
        return;
    }

    layers[static_cast<size_t>(index)] = { trigger, low, high };
    if (index > 0)
        layers[static_cast<size_t>(index - 1)].high = low - 1;
    if (index + 1 < static_cast<int>(layers.size()))
        layers[static_cast<size_t>(index + 1)].low = high + 1;
    if (!validLayers(layers))
    {
        message(juce::String::fromUTF8("Mantenha a velocity de cada captura dentro de sua camada, sem sobrepor as faixas."));
        return;
    }
    replaceLayers(std::move(layers), trigger);
}

void MappingView::add(int velocity)
{
    auto layers = currentLayers();
    auto it = std::find_if(layers.begin(), layers.end(),
                           [velocity](const auto& layer) { return velocity <= layer.high; });
    if (it == layers.end() || it->trigger == velocity)
    {
        message(juce::String::fromUTF8("Escolha outra velocity. Essa camada já existe."));
        return;
    }
    const int split = (it->trigger + velocity) / 2;
    if (velocity < it->trigger)
    {
        const VelocityLayer inserted { velocity, it->low, split };
        it->low = split + 1;
        layers.insert(it, inserted);
    }
    else
    {
        const VelocityLayer inserted { velocity, split + 1, it->high };
        it->high = split;
        layers.insert(std::next(it), inserted);
    }
    replaceLayers(std::move(layers), velocity);
}

void MappingView::remove()
{
    auto layers = currentLayers();
    if (layers.size() < 2)
        return;
    const auto i = static_cast<size_t>(selectedIndex());
    const auto removed = layers[i];
    if (i > 0)
        layers[i - 1].high = removed.high;
    else
        layers[i + 1].low = removed.low;
    const int newTrigger = (i > 0 ? layers[i - 1] : layers[i + 1]).trigger;
    layers.erase(layers.begin() + static_cast<std::ptrdiff_t>(i));
    replaceLayers(std::move(layers), newTrigger);
}

void MappingView::resetToDefault()
{
    settings.individualLayers.erase(root());
    rebuild();
    message(juce::String::fromUTF8("A zona voltou a usar as camadas padrão."));
}

void MappingView::replaceLayers(std::vector<VelocityLayer> layers, int velocity)
{
    selectedVelocity = velocity;
    if (customScope())
        settings.individualLayers[root()] = std::move(layers);
    else
    {
        settings.layers = std::move(layers);
        if (defaultLayersChanged)
            defaultLayersChanged(settings.layers);
    }
    rebuild();
    message(juce::String::fromUTF8("Mapa atualizado para a próxima captura."));
}

void MappingView::message(const juce::String& text)
{
    status.setText(text, juce::dontSendNotification);
    if (showStatus)
        showStatus(text);
}

bool MappingView::customScope() const { return scope.getSelectedId() == 2; }
int MappingView::root() const { return rootNote.getSelectedId() - 1; }

const KeyZone* MappingView::zoneForNote(int note) const
{
    const auto found = std::find_if(zones.begin(), zones.end(),
                                  [note](const auto& zone) { return note >= zone.low && note <= zone.high; });
    return found == zones.end() ? nullptr : &*found;
}

const std::vector<VelocityLayer>& MappingView::currentLayers() const
{
    if (customScope())
        if (const auto* zone = zoneForNote(root()))
            return zone->layers;
    return settings.layers;
}

int MappingView::selectedIndex() const
{
    const auto& layers = currentLayers();
    const auto found = std::find_if(layers.begin(), layers.end(),
                                   [this](const auto& layer) { return selectedVelocity <= layer.high; });
    return found == layers.end() ? 0 : static_cast<int>(std::distance(layers.begin(), found));
}

int MappingView::readVelocity(const juce::TextEditor& input)
{
    const int value = input.getText().getIntValue();
    return juce::isPositiveAndBelow(value - 1, 127) ? value : 0;
}

void MappingView::resized()
{
    auto top = getLocalBounds().reduced(20, 15).removeFromTop(31);
    scope.setBounds(top.removeFromLeft(148));
    top.removeFromLeft(7);
    rootNote.setBounds(top.removeFromLeft(136));
    top.removeFromLeft(7);
    viewRange.setBounds(top.removeFromLeft(126));
    fillKeys.setBounds(top.removeFromRight(142));
    top.removeFromRight(7);
    clearKeys.setBounds(top.removeFromRight(97));
    top.removeFromRight(7);
    resetButton.setBounds(top.removeFromRight(98));

    auto footer = getLocalBounds().reduced(20, 11);
    status.setBounds(footer.removeFromBottom(23));
    auto bottom = footer.removeFromBottom(30);
    removeButton.setBounds(bottom.removeFromRight(74));
    bottom.removeFromRight(5);
    addButton.setBounds(bottom.removeFromRight(73));
    bottom.removeFromRight(5);
    applyButton.setBounds(bottom.removeFromRight(66));
    bottom.removeFromRight(9);
    const int width = std::min(91, (bottom.getWidth() - 12) / 3);
    triggerNote.setBounds(bottom.removeFromLeft(width));
    bottom.removeFromLeft(6);
    minimum.setBounds(bottom.removeFromLeft(width));
    bottom.removeFromLeft(6);
    maximum.setBounds(bottom.removeFromLeft(width));
}

juce::Rectangle<int> MappingView::graph() const
{
    const int keyHeight = juce::jlimit(48, 74, getHeight() / 9);
    return getLocalBounds().reduced(20, 14).withTrimmedTop(44)
        .withTrimmedBottom(77 + keyHeight).withTrimmedLeft(33);
}

juce::Rectangle<int> MappingView::keyboard() const
{
    const auto area = graph();
    return { area.getX(), area.getBottom() + 1, area.getWidth(), juce::jlimit(48, 74, getHeight() / 9) };
}

std::pair<int, int> MappingView::visibleKeys() const
{
    if (viewRange.getSelectedId() == 1)
        return { std::min(21, settings.low), std::max(108, settings.high) };
    const int low = std::max(0, settings.low - 2);
    const int high = std::min(127, std::max(settings.high + 2, low + 11));
    return { std::min(low, high - 11), high };
}

int MappingView::xAt(int note) const
{
    const auto [low, high] = visibleKeys();
    return graph().getX() + juce::roundToInt(static_cast<double>(note - low) / (high - low + 1) * graph().getWidth());
}

int MappingView::yAt(int edge) const
{
    return graph().getBottom() - juce::roundToInt(static_cast<double>(edge - 1) / 127 * graph().getHeight());
}

void MappingView::paint(juce::Graphics& g)
{
    const auto plot = graph();
    g.setColour(graphSurface);
    g.fillRect(plot);
    const auto [low, high] = visibleKeys();
    for (int note = low; note <= high; ++note)
    {
        const int left = xAt(note);
        const int right = xAt(note + 1);
        if (blackKey(note))
        {
            g.setColour(rail);
            g.fillRect(left, plot.getY(), right - left, plot.getHeight());
        }
        g.setColour(note % 12 == 0 ? guide.brighter(0.17f) : guide.withAlpha(0.6f));
        g.drawVerticalLine(left, static_cast<float>(plot.getY()), static_cast<float>(plot.getBottom()));
    }
    g.setFont(juce::Font(juce::FontOptions(10.0f)));
    for (const int value : { 1, 32, 64, 96, 127 })
    {
        const int y = yAt(value == 127 ? 128 : value);
        g.setColour(guide);
        g.drawHorizontalLine(y, static_cast<float>(plot.getX()), static_cast<float>(plot.getRight()));
        g.setColour(muted);
        g.drawText(juce::String(value), plot.getX() - 31, y - 7, 25, 14, juce::Justification::centredRight);
    }
    drawLayers(g);
    if (zones.empty())
    {
        g.setColour(muted);
        g.setFont(juce::Font(juce::FontOptions(15.0f)));
        g.drawText("Clique numa tecla para marcar a primeira nota.", plot, juce::Justification::centred);
        g.setFont(juce::Font(juce::FontOptions(10.0f)));
    }
    drawKeyboard(g);

    const auto label = [&](const juce::String& name, const juce::TextEditor& input)
    {
        const auto bounds = input.getBounds();
        g.setFont(juce::Font(juce::FontOptions(11.0f)));
        g.setColour(muted);
        g.drawText(name, bounds.getX(), bounds.getY() - 15, bounds.getWidth(), 15,
                   juce::Justification::centredLeft);
    };
    label("Captura", triggerNote);
    label("De", minimum);
    label(juce::String::fromUTF8("Até"), maximum);
}

void MappingView::drawLayers(juce::Graphics& g) const
{
    const auto colourFor = [&](const KeyZone& zone)
    {
        return settings.individualLayers.contains(zone.root) ? teal : bronze;
    };
    g.setFont(juce::Font(juce::FontOptions(10.0f, juce::Font::bold)));
    for (const auto& zone : zones)
    {
        const auto colour = colourFor(zone);
        for (const auto& layer : zone.layers)
        {
            const int left = xAt(zone.low), right = xAt(zone.high + 1);
            const int top = yAt(layer.high + 1), bottom = yAt(layer.low);
            const juce::Rectangle<int> cell(left, top, right - left, bottom - top);
            const bool selected = zone.root == root() && selectedVelocity >= layer.low && selectedVelocity <= layer.high;
            const auto tile = cell.reduced(cell.getWidth() > 3 ? 1 : 0, cell.getHeight() > 3 ? 1 : 0);
            g.setColour(colour.withAlpha(selected ? 0.48f : 0.19f));
            g.fillRect(tile);
            g.setColour(colour.withAlpha(selected ? 1.0f : 0.35f));
            g.drawRect(tile);
            if (tile.getWidth() >= 22 && tile.getHeight() >= 14)
            {
                g.setColour(ink.withAlpha(selected ? 1.0f : 0.8f));
                g.drawText(juce::String(layer.trigger), tile, juce::Justification::centred);
            }
        }
    }
}

juce::Rectangle<int> MappingView::keyBounds(int note) const
{
    const auto strip = keyboard();
    if (blackKey(note))
        return { xAt(note), strip.getY(), std::max(2, xAt(note + 1) - xAt(note)), strip.getHeight() * 2 / 3 };

    const int start = blackKey(note - 1) ? (xAt(note - 1) + xAt(note)) / 2 : xAt(note);
    const int end = blackKey(note + 1) ? (xAt(note + 1) + xAt(note + 2)) / 2 : xAt(note + 1);
    return { start, strip.getY(), std::max(1, end - start - 1), strip.getHeight() };
}

int MappingView::noteAtKey(juce::Point<int> point) const
{
    const auto [low, high] = visibleKeys();
    for (const auto black : { true, false })
        for (int note = low; note <= high; ++note)
            if (blackKey(note) == black && keyBounds(note).contains(point))
                return note;
    return -1;
}

void MappingView::drawKeyboard(juce::Graphics& g) const
{
    const auto keyStrip = keyboard();
    const auto [low, high] = visibleKeys();
    const juce::Graphics::ScopedSaveState state(g);
    g.reduceClipRegion(keyStrip);

    for (int note = low; note <= high; ++note)
    {
        if (blackKey(note))
            continue;
        const auto key = keyBounds(note);
        const auto* zone = zoneForNote(note);
        const bool marked = zone != nullptr && zone->root == note;
        const bool active = note >= settings.low && note <= settings.high;
        g.setColour(marked ? bronze : active ? juce::Colour(0xffe2dad3) : juce::Colour(0xff706973));
        g.fillRoundedRectangle(key.toFloat(), 2.0f);
        if (note == root())
        {
            g.setColour(juce::Colour(0xff8a5030));
            g.fillRect(key.withTrimmedTop(key.getHeight() - 4));
        }
        if (note % 12 == 0 && key.getWidth() >= 13)
        {
            g.setColour(juce::Colour(0xff25202a));
            g.drawText(noteName(note), key.withTrimmedTop(24), juce::Justification::centred);
        }
    }

    for (int note = low; note <= high; ++note)
    {
        if (!blackKey(note))
            continue;
        const auto key = keyBounds(note);
        const auto* zone = zoneForNote(note);
        const bool marked = zone != nullptr && zone->root == note;
        g.setColour(marked ? bronze.darker(0.36f) : juce::Colour(0xff17151b));
        g.fillRoundedRectangle(key.toFloat(), 2.0f);
        g.setColour(note == root() ? bronze : guide);
        g.drawRoundedRectangle(key.toFloat().reduced(0.5f), 2.0f, 1.0f);
    }
}

void MappingView::mouseDown(const juce::MouseEvent& event)
{
    if (!isEnabled())
        return;
    const auto point = event.getPosition();
    if (keyboard().contains(point))
    {
        const int note = noteAtKey(point);
        if (note < 0)
            return;
        if (event.mods.isRightButtonDown() && audition)
        {
            const auto key = keyBounds(note);
            const int velocity = 1 + (point.y - key.getY()) * 126 / (key.getHeight() - 1);
            endAudition();
            soundingNote = note;
            status.setText(noteName(note) + "   |   Velocity " + juce::String(velocity),
                           juce::dontSendNotification);
            if (const auto error = audition(note, velocity); error.isNotEmpty())
            {
                message(error);
            }
        }
        else if (event.mods.isLeftButtonDown())
        {
            toggleMark(note);
        }
        return;
    }

    const auto plot = graph();
    if (!plot.contains(point) || !event.mods.isLeftButtonDown())
        return;
    const auto [low, high] = visibleKeys();
    const int note = low + (point.x - plot.getX()) * (high - low + 1) / plot.getWidth();
    if (const auto* zone = zoneForNote(note))
    {
        rootNote.setSelectedId(zone->root + 1, juce::dontSendNotification);
        selectedVelocity = 1 + (plot.getBottom() - 1 - event.y) * 127 / plot.getHeight();
        refreshEditor();
        if (event.getNumberOfClicks() > 1)
            add(selectedVelocity);
    }
}

void MappingView::mouseUp(const juce::MouseEvent&)
{
    endAudition();
}

void MappingView::visibilityChanged()
{
    if (!isShowing())
        endAudition();
}

void MappingView::endAudition()
{
    if (soundingNote >= 0 && audition)
        audition(soundingNote, 0);
    soundingNote = -1;
}
}
