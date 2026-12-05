#pragma once
#include "Common.h"
namespace catlive {
inline constexpr auto audioMediaExtensions = "wav;wave;aif;aiff;aifc;w64;caf;au;snd;mp1;mp2;mp3;mpa;aac;adts;m4a;m4b;m4r;alac;flac;ogg;oga;opus;ac3;ec3;eac3;wma;mka";
inline constexpr auto videoMediaExtensions = "mp4;mov;m4v;avi;mkv;webm;wmv;mpg;mpeg;ts;mts;m2ts;3gp;3g2";
inline String audioMediaWildcards() { return "*." + String(audioMediaExtensions).replace(";", ";*."); }
inline String videoMediaWildcards() { return "*." + String(videoMediaExtensions).replace(";", ";*."); }
struct MediaSourceInfo { double duration=0; bool audio=false, video=false; };
MediaSourceInfo inspectMediaSource(const File &);
Image decodeVideoFrame(const File &, double seconds, double *actualSeconds = nullptr);
void registerMediaSourceFormat(AudioFormatManager &);
MediaSourceInfo inspectFFmpegMedia(const File &);
std::unique_ptr<AudioFormatReader> openFFmpegAudio(const File &);
}
