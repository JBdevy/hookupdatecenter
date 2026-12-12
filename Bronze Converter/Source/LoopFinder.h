#pragma once
// Loop point search for captured samples, without JUCE so it can be tested alone.
//
// Match quality comes first: the waveform around the end (before and after it)
// must be the same as around the start, so the jump back is inaudible. Length
// only breaks ties between joins that are practically as good as the best one.
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <functional>
#include <optional>
#include <utility>
#include <vector>

namespace bronze::loopfinder
{
template <class Channel>
std::optional<std::pair<int, int>> find(const std::vector<Channel>& channels, int sustain, int frames, int rate,
                                        double pcmScale, const std::function<bool()>& cancelled)
{
    if (channels.empty() || rate <= 0)
        return {};
    const int before = std::max(64, rate / 50);           // waveform compared before each point
    const int after = std::max(32, rate / 200);           // and after it
    const int levelWindow = std::max(before, rate / 25);  // level compared before each point
    const int separation = std::max(before, rate / 10);   // shortest loop accepted
    const int available = std::min(sustain, frames - 8);
    const int searchStart = std::max(levelWindow + 8, available / 6);
    const int endLimit = available - after - 8;
    if (endLimit - searchStart < separation + before)
        return {};

    const double audibleFloor = 96.0 * (pcmScale / 32768.0);
    const double noiseFloor = 45.0 * (pcmScale / 32768.0);
    const auto value = [&](size_t c, int i) { return static_cast<double>(channels[c][static_cast<size_t>(i)]); };
    const auto mono = [&](int i)
    {
        double sum = 0;
        for (size_t c = 0; c < channels.size(); ++c)
            sum += value(c, i);
        return sum;
    };

    // Every rising zero crossing of the mix where the note is audible.
    std::vector<int> crossings;
    for (int i = searchStart; i <= endLimit; ++i)
    {
        if (mono(i - 1) < 0 && mono(i) >= 0)
        {
            bool audible = false;
            for (size_t c = 0; c < channels.size() && !audible; ++c)
                for (int k = i - before; k < i && !audible; k += 4)
                    audible = std::abs(value(c, k)) > audibleFloor;
            if (audible)
                crossings.push_back(i);
        }
    }
    if (crossings.size() < 2)
        return {};

    const auto rms = [&](size_t c, int at)
    {
        double sum = 0;
        int count = 0;
        for (int k = at - levelWindow; k < at; k += 2, ++count)
            sum += value(c, k) * value(c, k);
        return std::sqrt(sum / std::max(1, count));
    };
    std::vector<std::vector<double>> levels(channels.size(), std::vector<double>(crossings.size()));
    for (size_t c = 0; c < channels.size(); ++c)
        for (size_t k = 0; k < crossings.size(); ++k)
            levels[c][k] = rms(c, crossings[k]);
    const auto levelPenalty = [](double first, double second)
    {
        // About 0.014 for a 1.5 dB difference, 0.03 for 2 dB.
        const double level = first > 0 && second > 0 ? std::log(first / second) : 1.0;
        return 0.5 * level * level;
    };

    // Residual of the end against the start, relative to their energy, worst channel.
    // The step at the join itself counts on top, against the local slope.
    const auto error = [&](int start, int end, int stride, double levelTerm)
    {
        double worst = levelTerm;
        for (size_t c = 0; c < channels.size(); ++c)
        {
            double delta = 0, energy = 0, slope = 0;
            int count = 0;
            for (int offset = -before; offset < after; offset += stride, ++count)
            {
                const double a = value(c, start + offset), b = value(c, end + offset);
                delta += (a - b) * (a - b);
                energy += a * a + b * b;
            }
            if (energy <= noiseFloor * noiseFloor * count)
                continue;
            for (int k = 1; k <= 4; ++k)
                slope += std::abs(value(c, start + k) - value(c, start + k - 1))
                       + std::abs(value(c, end - k) - value(c, end - k - 1));
            slope = std::max(slope / 8, noiseFloor);
            // Across the join the last frame before the end is followed by the start:
            // the start must be what would have come at the end.
            const double jump = std::abs(value(c, start) - value(c, end)) / slope;
            worst = std::max(worst, delta / energy + 0.004 * jump * jump + levelTerm);
        }
        return worst;
    };

    // Starts spread over the first part of the region; every crossing is a possible end.
    const size_t startCount = 64;
    std::vector<size_t> starts;
    const size_t startSpan = std::max<size_t>(1, crossings.size() * 3 / 4);
    for (size_t k = 0; k < startCount; ++k)
        starts.push_back(std::min(startSpan - 1, startSpan * k / startCount));
    starts.erase(std::unique(starts.begin(), starts.end()), starts.end());
    const int coarse = std::max(2, rate / 11025);
    const int quick = std::max(coarse, before / 24);

    struct Candidate { double score; int start, end; };
    std::vector<Candidate> candidates;
    const size_t keep = 48;
    for (const size_t s : starts)
    {
        if (cancelled && cancelled())
            return {};
        for (size_t e = s + 1; e < crossings.size(); ++e)
        {
            const int start = crossings[s], end = crossings[e];
            if (end - start < separation)
                continue;
            double levelTerm = 0;
            for (size_t c = 0; c < channels.size(); ++c)
                levelTerm = std::max(levelTerm, levelPenalty(levels[c][s], levels[c][e]));
            if (levelTerm >= 0.03)
                continue;
            const bool full = candidates.size() >= keep;
            if (full && levelTerm >= candidates.back().score)
                continue;
            // A sparse look first; only promising pairs get the closer comparison.
            if (full && error(start, end, quick, levelTerm) > candidates.back().score * 1.5 + 0.02)
                continue;
            const double score = error(start, end, coarse, levelTerm);
            if (!full || score < candidates.back().score)
            {
                const auto at = std::upper_bound(candidates.begin(), candidates.end(), score,
                    [](double v, const Candidate& c) { return v < c.score; });
                candidates.insert(at, { score, start, end });
                if (candidates.size() > keep)
                    candidates.pop_back();
            }
        }
    }
    if (candidates.empty())
        return {};

    // Refine the end sample by sample around each crossing, at full resolution.
    const int reach = std::max(6, rate / 3000);
    std::vector<Candidate> refined;
    for (const auto& candidate : candidates)
    {
        if (cancelled && cancelled())
            return {};
        Candidate best { 1e9, candidate.start, candidate.end };
        std::vector<double> startLevels;
        for (size_t c = 0; c < channels.size(); ++c)
            startLevels.push_back(rms(c, candidate.start));
        for (int end = std::max(candidate.start + separation, candidate.end - reach);
             end <= std::min(endLimit, candidate.end + reach); ++end)
        {
            double levelTerm = 0;
            for (size_t c = 0; c < channels.size(); ++c)
                levelTerm = std::max(levelTerm, levelPenalty(startLevels[c], rms(c, end)));
            const double score = error(candidate.start, end, 1, levelTerm);
            if (score < best.score)
                best = { score, candidate.start, end };
        }
        refined.push_back(best);
    }

    const double bestScore = std::min_element(refined.begin(), refined.end(),
        [](const auto& a, const auto& b) { return a.score < b.score; })->score;
    if (bestScore > 0.06)
        return {};
    // Length only decides among joins practically as clean as the best one.
    const double accepted = bestScore + std::max(0.002, bestScore * 0.15);
    std::optional<Candidate> chosen;
    for (const auto& candidate : refined)
        if (candidate.score <= accepted
            && (!chosen || candidate.end - candidate.start > chosen->end - chosen->start))
            chosen = candidate;
    return std::pair { chosen->start, chosen->end };
}
}
