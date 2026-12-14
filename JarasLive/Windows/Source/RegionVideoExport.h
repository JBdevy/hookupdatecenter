#pragma once
#include "Common.h"
#include <atomic>
#include <functional>
namespace catlive {
// Which sound goes into a region video export (same choices as on the Mac).
enum class RegionVideoAudio { original, region, none };

namespace regionVideoExport {
struct Options {
    RegionVideoAudio audio = RegionVideoAudio::region;
    bool includeImages = true;
    int width = 1920, height = 1080;
};
// True when the region holds projection images (the panel asks about them only then).
bool hasImages(const jaras::Song &, const jaras::Part &);
// Exports what the projection shows inside the region as one .mp4, like an editor:
// the first unmuted track wins from the top down, gaps stay black and the file
// lasts exactly as long as the region. Returns the written file.
File run(const jaras::Project &, const jaras::Song &, const jaras::Part &, const File &media,
         const File &destination, const Options &, std::atomic<bool> &cancel,
         const std::function<void(double)> &progress);
}
}
