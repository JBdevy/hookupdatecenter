#pragma once
#include <algorithm>
#include <set>
#include <utility>
#include <vector>

namespace catlive::timelineSelection {
template <class ID>
std::set<ID> interval(const std::vector<ID>& ordered, const ID& anchor, const ID& target) {
    const auto first = std::find(ordered.begin(), ordered.end(), anchor);
    const auto last = std::find(ordered.begin(), ordered.end(), target);
    if (first == ordered.end() || last == ordered.end()) return {target};
    return {std::min(first, last), std::max(first, last) + 1};
}

template<class ID>
struct ItemSpan {
    ID id;
    int row;
    double start, end;
};

template<class ID>
std::set<ID> itemRange(const std::vector<ItemSpan<ID>>& items, const ID& anchor, const ID& target,
                       const std::set<ID>& selected = {}) {
    auto locate = [&](const ID& id) {
        return std::find_if(items.begin(), items.end(), [&](const auto& item) { return item.id == id; });
    };
    const auto a = locate(anchor), b = locate(target);
    if (a == items.end() || b == items.end() || a == b) return {target};
    if (a->row == b->row) {
        auto precedes = [](const auto& x, const auto& y) {
            return x.start == y.start ? x.id < y.id : x.start < y.start;
        };
        const auto [first, last] = std::minmax(*a, *b, precedes);
        std::set<ID> result;
        for (const auto& item : items)
            if (item.row == a->row && !precedes(item, first) && !precedes(last, item))
                result.insert(item.id);
        return result;
    }
    const auto firstRow = std::min(a->row, b->row), lastRow = std::max(a->row, b->row);
    std::set<ID> result = {anchor, target};
    std::vector<std::pair<double, double>> source;
    if (selected.size() > 1) {
        for (const auto& item : items) {
            if (item.row != a->row || !selected.count(item.id)) continue;
            result.insert(item.id);
            source.emplace_back(item.start, item.end);
        }
    }
    if (source.size() < 2) {
        const auto start = std::min(a->start, b->start), end = std::max(a->end, b->end);
        for (const auto& item : items)
            if (item.row >= firstRow && item.row <= lastRow && std::min(item.end, end) - std::max(item.start, start) > 1e-9)
                result.insert(item.id);
        return result;
    }

    std::sort(source.begin(), source.end());
    std::vector<std::pair<double, double>> columns;
    for (const auto& [start, end] : source) {
        if (end - start <= 1e-9) continue;
        if (!columns.empty() && start <= columns.back().second)
            columns.back().second = std::max(end, columns.back().second);
        else columns.emplace_back(start, end);
    }
    for (const auto& item : items) {
        if (item.row == a->row || item.row < firstRow || item.row > lastRow) continue;
        const auto column = std::partition_point(columns.begin(), columns.end(),
            [&](const auto& span) { return span.second - item.start <= 1e-9; });
        if (column != columns.end() && std::min(column->second, item.end) - std::max(column->first, item.start) > 1e-9)
            result.insert(item.id);
    }
    return result;
}
}
