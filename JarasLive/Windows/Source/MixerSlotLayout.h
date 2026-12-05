#pragma once
#include <algorithm>
namespace catlive {
struct MixerSlotSections {
    static constexpr int bypassRowHeight = 26, sessionRowHeight = 21, routingDividerHeight = 9;
    int plugins = 0, outputs = 0, divider = 0;
    MixerSlotSections(int height, int outputCount, bool secondRow = false, bool separatedRouting = false,
                      int routingHeight = -1) {
        height = std::max(0, height);
        if (height < bypassRowHeight + 19) {
            plugins = height;
            return;
        }
        const int afterBypass = height - bypassRowHeight - sessionRowHeight;
        const int extra = separatedRouting && afterBypass >= 38 ? routingDividerHeight : 0;
        const int midpoint = std::max(19, (height - bypassRowHeight) / 2 - extra);
        const int preferredRouting = separatedRouting ? 21 + extra + 19 : 19;
        const int minimumRouting = afterBypass >= 19 + preferredRouting ? preferredRouting : 19;
        plugins = afterBypass >= 38 ? std::min(midpoint, afterBypass - minimumRouting) : midpoint;
        const int spaceBelow = height - plugins - bypassRowHeight;
        const int reserved = spaceBelow >= sessionRowHeight ? sessionRowHeight : 0;
        divider = bypassRowHeight + (secondRow ? reserved : 0);
        outputs = outputCount > 0 ? spaceBelow - reserved : 0;
        if (routingHeight >= 0) {
            const int needed = std::min(outputs, routingHeight);
            plugins += outputs - needed;
            outputs = needed;
        }
    }
};

struct MixerRoutingRows {
    static constexpr int stride = 21, rowHeight = 19;
    int count, busIndex, outputIndex = -1;

    int rowTop(int row) const {
        const int dividers = int(busIndex >= 0 && row >= busIndex) + int(outputIndex >= 0 && row >= outputIndex);
        return row * stride + dividers * MixerSlotSections::routingDividerHeight;
    }
    int viewportTop(int first) const {
        return rowTop(first) - (first == busIndex || first == outputIndex ? MixerSlotSections::routingDividerHeight : 0);
    }
    int contentHeight() const {
        return std::max(0, rowTop(count) - (stride - rowHeight));
    }
    int rowAt(int y, int first) const {
        if (y < 0) return -1;
        y += viewportTop(first);
        for (int index : {busIndex, outputIndex}) {
            if (index < 0 || y < index * stride) continue;
            if (y < index * stride + MixerSlotSections::routingDividerHeight) return -1;
            y -= MixerSlotSections::routingDividerHeight;
        }
        return y % stride < rowHeight && y / stride < count ? y / stride : -1;
    }
    int maximumFirstRow(int height) const {
        if (height <= 0 || count <= 1) return 0;
        const int remaining = contentHeight() - height;
        int first = std::clamp((remaining + stride - 1) / stride, 0, count - 1);
        while (first > 0 && viewportTop(first - 1) >= remaining) --first;
        return first;
    }
};
}
