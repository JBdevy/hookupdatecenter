#!/bin/bash
# Build the standalone, file-only decoder used when Core Audio cannot open a stem.
set -euo pipefail
dest=${1:?Usage: build-macos-audio-decoder.sh OUTPUT}
mkdir -p "$(dirname "$dest")"
dest="$(cd "$(dirname "$dest")" && pwd)/$(basename "$dest")"
version=8.1.2
script_dir="$(cd "$(dirname "$0")" && pwd)"
archive="${FFMPEG_SOURCE_ARCHIVE:-$script_dir/../Apple/MediaDecoder/ffmpeg-$version.tar.xz}"
if [[ -f $archive ]]; then
    archive="$(cd "$(dirname "$archive")" && pwd)/$(basename "$archive")"
elif [[ -f "$script_dir/ffmpeg-$version.tar.xz" ]]; then
    archive="$script_dir/ffmpeg-$version.tar.xz"
fi
work="$(mktemp -d "${TMPDIR:-/tmp}/catlive-decoder.XXXXXX")"
trap 'rm -rf "$work"' EXIT
cd "$work"
if [[ -f $archive ]]; then
    cp "$archive" source.tar.xz
else
    curl --fail --location --retry 3 "https://ffmpeg.org/releases/ffmpeg-$version.tar.xz" -o source.tar.xz
fi
echo '464beb5e7bf0c311e68b45ae2f04e9cc2af88851abb4082231742a74d97b524c  source.tar.xz' | shasum -a 256 -c -
tar -xf source.tar.xz
for arch in arm64 x86_64; do
    mkdir "$work/$arch"
    cd "$work/$arch"
    "$work/ffmpeg-$version/configure" --arch="$arch" --target-os=darwin --enable-cross-compile \
        --cc="clang -arch $arch -mmacosx-version-min=12.0" --disable-asm --disable-autodetect \
        --disable-everything --disable-network --disable-doc --disable-debug --disable-ffplay --disable-ffprobe \
        --disable-avdevice --disable-swscale --enable-small --enable-protocol=file \
        --enable-demuxer=asf,matroska,mpegps,mp3,mov,ogg,caf,w64,aac,ac3,eac3,flac,wav,aiff,au \
        --enable-decoder=wmav1,wmav2,wmapro,wmalossless,opus,vorbis,mp1,mp2,mp3,aac,alac,flac,ac3,eac3,pcm_s16le,pcm_s24le,pcm_s32le,pcm_f32le,pcm_s16be,pcm_s24be,pcm_mulaw,adpcm_ima_qt \
        --enable-parser=mpegaudio,aac,opus,vorbis,flac,ac3 --enable-muxer=caf \
        --enable-filter=aresample,aformat --enable-encoder=pcm_f32le
    make -j"${CATLIVE_BUILD_JOBS:-4}" ffmpeg
    strip -x ffmpeg
done
lipo -create "$work/arm64/ffmpeg" "$work/x86_64/ffmpeg" -output "$work/CatLiveAudioDecoder"
codesign --force --sign - "$work/CatLiveAudioDecoder"
install -m 755 "$work/CatLiveAudioDecoder" "$dest"
