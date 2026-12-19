#pragma once
#include "Automation.h"
#include "Session.h"
namespace catlive {
class EnvelopeLane final : public Component {
  public:
    EnvelopeLane(Session &s, ID track, var curve, std::function<float(double)> x,
                 std::function<double(float)> time, std::function<double(double, ModifierKeys)> snap,
                 std::function<void(double)> seek, std::function<void(String)> report)
        : session(s), trackID(std::move(track)), envelope(std::move(curve)), xAt(std::move(x)),
          timeAt(std::move(time)), snapTime(std::move(snap)), seekTo(std::move(seek)), error(std::move(report)) {
        setWantsKeyboardFocus(true);
        setComponentID("envelopeLane");
        setMouseCursor(MouseCursor::CrosshairCursor);
    }
    void paint(Graphics &g) override {
        g.fillAll(theme::background.brighter(.03f));
        g.setColour(theme::line);
        g.drawHorizontalLine(0, 0.f, (float)getWidth());
        if (range) {
            const float left = xAt(range->first), right = xAt(range->second);
            g.setColour(theme::green.withAlpha(.26f));
            g.fillRect(left, 0.f, right - left, float(getHeight()));
        }
        const auto points = list(get(envelope, "points"));
        const auto &curve = displayCurve();
        Path path;
        for (int x = 0; x <= getWidth(); x += 2) {
            const float y = yAt(curve.value(timeAt((float)x)));
            if (x == 0)
                path.startNewSubPath(0, y);
            else
                path.lineTo((float)x, y);
        }
        g.setColour(flag(envelope, "enabled", true) ? theme::green : theme::secondary);
        g.strokePath(path, PathStrokeType(1.2f));
        for (const auto &point : points) {
            const float x = xAt(num(point, "time")), y = yAt(num(point, "value"));
            if (x < -6 || x > getWidth() + 6)
                continue;
            g.setColour(str(point, "id") == selected ? Colours::white : theme::green);
            g.fillEllipse(x - 3, y - 3, 6, 6);
        }
    }
    bool displays(const ID &track, const var &curve) const { return trackID == track && str(envelope,"id") == str(curve,"id"); }
    void refreshEnvelope(var curve) {
        envelope = std::move(curve);
        renderedCurve.reset();
        repaint();
    }
    void mouseDown(const MouseEvent &e) override {
        grabKeyboardFocus();
        selected.clear();
        dragging = false;
        dragCancelled = false;
        dragOriginal = var();
        rangeStart.reset();
        const auto time = snapTime(timeAt(e.position.x), e.mods);
        if (!e.mods.isPopupMenu()) {
            range.reset();
            seekTo(time);
        }
        const auto points = list(get(envelope, "points"));
        for (const auto &point : points)
            if (std::abs(xAt(num(point, "time")) - e.position.x) < 8 &&
                std::abs(yAt(num(point, "value")) - e.position.y) < 9) {
                selected = str(point, "id");
                break;
            }
        // Cópia funda: o arrasto altera o envelope no lugar e o Esc volta a esta versão.
        if (selected.isNotEmpty() && !e.mods.isPopupMenu()) dragOriginal = envelope.clone();
        if (e.mods.isPopupMenu()) {
            PopupMenu menu;
            menu.addItem(7, localization::translate("Copy"), range.has_value());
            menu.addItem(8, localization::translate("Paste"), !clipboard.empty());
            if (selected.isNotEmpty()) {
                menu.addSeparator();
                for (int i = 0; i < int(shapeTitles.size()); ++i)
                    menu.addItem(2 + i, localization::translate(shapeTitles[size_t(i)]));
            }
            menu.showMenuAsync(
                PopupMenu::Options().withTargetComponent(this),
                [safe = SafePointer<EnvelopeLane>(this)](int action) {
                    if (!safe)
                        return;
                    if (action == 7 || action == 8) {
                        safe->performClipboard(action == 7);
                    } else if (action >= 2 && action <= 6) {
                        auto points = list(get(safe->envelope, "points"));
                        for (auto &point : points)
                            if (str(point, "id") == safe->selected)
                                put(point, "shape", shapeTokens[size_t(action - 2)]);
                        put(safe->envelope, "points", points);
                        safe->renderedCurve.reset();
                        safe->commit();
                    }
                });
        } else if (selected.isEmpty() && e.getNumberOfClicks() == 1) {
            rangeStart = time;
        }
        repaint();
    }
    void mouseDoubleClick(const MouseEvent &e) override {
        if (!e.mods.isPopupMenu() && selected.isEmpty())
            add(e.position, e.mods);
    }
    void mouseDrag(const MouseEvent &e) override {
        if (e.mods.isPopupMenu() || dragCancelled) return;
        if (rangeStart) {
            if (std::abs(e.getDistanceFromDragStartX()) < 3 && !range) return;
            const auto end = snapTime(timeAt(e.position.x), e.mods);
            if (std::abs(end - *rangeStart) >= .000001)
                range = std::pair{std::min(*rangeStart, end), std::max(*rangeStart, end)};
            else range.reset();
            repaint();
            return;
        }
        if (selected.isEmpty()) return;
        auto points = list(get(envelope, "points"));
        for (auto point : points)
            if (str(point, "id") == selected) {
                put(point, "time", snapTime(timeAt(e.position.x), e.mods));
                put(point, "value", valueAt(e.position.y));
                automation::insert(envelope, point);
                renderedCurve.reset();
                dragging = true;
                repaint();
                break;
            }
    }
    void mouseUp(const MouseEvent &) override {
        rangeStart.reset();
        dragOriginal = var();
        if (dragCancelled) { dragCancelled = false; dragging = false; return; }
        if (dragging) {
            dragging = false;
            commit();
        }
    }
    bool keyPressed(const KeyPress &key) override {
        const auto mods = key.getModifiers();
        const int code = key.getKeyCode();
        if (mods.isCtrlDown() && !mods.isAltDown() && !mods.isShiftDown()) {
            if (code == 'c' || code == 'C' || code == 3) { performClipboard(true); return true; }
            if (code == 'v' || code == 'V' || code == 22) { performClipboard(false); return true; }
        }
        // Esc como no Mac: desfaz o arrasto do ponto; sem arrasto, limpa seleção e faixa.
        if (key == KeyPress::escapeKey && (dragging || rangeStart) && !dragOriginal.isVoid()) {
            envelope = dragOriginal; dragOriginal = var();
            renderedCurve.reset();
            dragging = false; dragCancelled = true;
            range.reset(); rangeStart.reset();
            repaint(); return true;
        }
        if (key == KeyPress::escapeKey && rangeStart) {
            range.reset(); rangeStart.reset(); dragCancelled = true; repaint(); return true;
        }
        if (key == KeyPress::escapeKey && (range || selected.isNotEmpty())) {
            range.reset(); selected.clear(); repaint(); return true;
        }
        if (key == KeyPress::deleteKey || key == KeyPress::backspaceKey) {
            if (selected.isNotEmpty()) { remove(); return true; }
            return range.has_value();
        }
        return false;
    }

  private:
    Session &session;
    ID trackID;
    var envelope;
    String selected;
    bool dragging = false;
    bool dragCancelled = false;
    var dragOriginal;
    std::function<float(double)> xAt;
    std::function<double(float)> timeAt;
    std::function<double(double, ModifierKeys)> snapTime;
    std::function<void(double)> seekTo;
    std::function<void(String)> error;
    std::optional<double> rangeStart;
    std::optional<std::pair<double, double>> range;
    inline static std::vector<AutomationCurve::Point> clipboard;
    static constexpr std::array<const char *, 5> shapeTokens{"linear", "square", "smooth", "fastStart", "fastEnd"};
    static constexpr std::array<const char *, 5> shapeTitles{"Linear", "Square", "Smooth", "Fast start", "Fast end"};

    std::optional<AutomationCurve> renderedCurve;
    const AutomationCurve &displayCurve() {
        if (renderedCurve) return *renderedCurve;
        auto visible = envelope.clone();
        put(visible, "enabled", true);
        put(visible, "visible", true);
        auto target = object();
        put(target, "kind", "volume");
        put(visible, "target", target);
        auto settings = object();
        put(settings, "envelopes", Array<var>{visible});
        AutomationProgram program;
        program.prepare(settings);
        renderedCurve = std::move(program.curves.front());
        return *renderedCurve;
    }

    void performClipboard(bool copy) {
        if (copy) {
            if (!range) return;
            const auto [start, end] = *range;
            const auto &curve = displayCurve();
            std::vector<double> boundaries{start};
            for (const auto &point : curve.points)
                if (point.time > start && point.time < end) boundaries.push_back(point.time);
            boundaries.push_back(end);
            clipboard.clear();
            auto source = curve.points.begin();
            for (size_t i = 1; i < boundaries.size(); ++i) {
                const auto first = boundaries[i - 1], last = boundaries[i];
                while (source != curve.points.end() && source->time <= first) ++source;
                const auto *previous = source == curve.points.begin() ? nullptr : &*(source - 1);
                const auto shape = previous ? previous->shape : AutomationCurve::linear;
                const bool partial = previous && source != curve.points.end()
                    && (previous->time != first || source->time != last);
                const bool sample = previous && source != curve.points.end() && shape != AutomationCurve::square
                    && (curve.linearGain || (partial && shape != AutomationCurve::linear));
                const int count = sample ? std::max(1, int(std::min(32., (last - first) * 1e6))) : 1;
                for (int step = 0; step < count; ++step) {
                    const double time = first + (last - first) * step / count;
                    clipboard.push_back({time - start, curve.value(time), sample ? AutomationCurve::linear : shape});
                }
            }
            clipboard.push_back({end - start, curve.value(end), AutomationCurve::linear});
        } else {
            if (clipboard.empty() || jaras::projectSync::readOnly()) return;
            const auto &curve = displayCurve();
            const auto start = session.transport().editPosition, end = start + clipboard.back().time;
            if (!std::isfinite(start) || !std::isfinite(end) || start < 0) return;
            auto points = list(get(envelope, "points"));
            Array<var> result;
            auto next = points.begin();
            while (next != points.end() && num(*next, "time") < start) result.add(*next++);
            auto addPoint = [&](double time, double value, AutomationCurve::Shape shape) {
                auto point = object();
                put(point, "id", text(uuid()));
                put(point, "time", time);
                put(point, "value", value);
                put(point, "shape", shapeTokens[size_t(shape)]);
                result.add(point);
            };
            const double before = start - .00001, after = end + .00001;
            if (before >= 0 && (result.isEmpty() || num(result.getLast(), "time") < before))
                addPoint(before, curve.value(before), AutomationCurve::square);
            for (const auto &point : clipboard) {
                const auto time = start + point.time;
                if (!result.isEmpty() && num(result.getLast(), "time") == time) result.removeLast();
                addPoint(time, point.value, point.shape);
            }
            while (next != points.end() && num(*next, "time") <= end) ++next;
            if (after > end && (next == points.end() || num(*next, "time") > after)) {
                const auto tail = std::upper_bound(curve.points.begin(), curve.points.end(), after,
                    [](double time, const AutomationCurve::Point &point) { return time < point.time; });
                addPoint(after, curve.value(after),
                         tail == curve.points.begin() ? AutomationCurve::linear : (tail - 1)->shape);
            }
            while (next != points.end()) result.add(*next++);
            put(envelope, "points", result);
            renderedCurve.reset();
            range = std::pair{start, end};
            selected.clear();
            repaint();
            commit();
        }
    }
    float yAt(double value) const {
        return 4 + (getHeight() - 8) * (1 - (float)jlimit(0., 1., value));
    }
    double valueAt(float y) const {
        return jlimit(0., 1., 1 - (y - 4) / std::max(1., getHeight() - 8.));
    }
    void add(Point<float> position, ModifierKeys mods) {
        auto point = object();
        selected = text(uuid());
        put(point, "id", selected);
        put(point, "time", snapTime(timeAt(position.x), mods));
        put(point, "value", valueAt(position.y));
        put(point, "shape", "linear");
        automation::insert(envelope, point);
        renderedCurve.reset();
        commit();
    }
    void remove() {
        auto points = list(get(envelope, "points"));
        for (int i = points.size(); --i >= 0;)
            if (str(points[i], "id") == selected)
                points.remove(i);
        put(envelope, "points", points);
        renderedCurve.reset();
        selected.clear();
        commit();
    }
    void commit() {
        // A successful edit rebuilds timeline children; hold all data before entering Session.
        const auto curve = envelope.clone();
        const auto curveID = str(curve, "id");
        const auto target = trackID;
        auto report = error;
        try {
            session.edit([&](jaras::Project &p) {
                for (auto &s : p.songs)
                    for (auto &t : s.tracks)
                        if (t.id == target) {
                            auto settings = automation::settings(t);
                            auto points = list(get(settings, "envelopes"));
                            for (auto &entry : points)
                                if (str(entry, "id") == curveID)
                                    entry = curve;
                            put(settings, "envelopes", points);
                            t.automationJSON = utf8(JSON::toString(settings, true));
                        }
            });
        } catch (const std::exception &e) {
            if (report)
                report(String::fromUTF8(e.what()));
        }
    }
};
} // namespace catlive
