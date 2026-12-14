#include "native_video_decoder.h"

#ifdef _WIN32
#include "MediaSource.h"
#include "OggOpusSeekIndex.h"
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <d3d11.h>
#include <mmsystem.h>
#include <wrl/client.h>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/buffer.h>
#include <libavutil/frame.h>
#include <libavutil/hwcontext.h>
#include <libavutil/hwcontext_d3d11va.h>
#include <libavutil/pixfmt.h>
#include <libavutil/samplefmt.h>
#include <libswscale/swscale.h>
}

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <limits>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace vshook_video {
namespace {

std::string parentPath(const std::string& value)
{
  const std::size_t slash = value.find_last_of("/\\");
  return slash == std::string::npos
    ? std::string() : value.substr(0, slash);
}

std::string joinPath(
  const std::string& left,
  const std::string& right)
{
  if (left.empty()) return right;
  if (right.empty()) return left;
  constexpr char separator = '\\';
  const char last = left.back();
  if (last == '/' || last == '\\') return left + right;
  return left + separator + right;
}

std::wstring utf8ToWide(const std::string& value)
{
  if (value.empty()) return {};
  const int size = MultiByteToWideChar(
    CP_UTF8, 0, value.c_str(), -1, nullptr, 0);
  if (size <= 1) return {};
  std::wstring result(static_cast<std::size_t>(size), L'\0');
  MultiByteToWideChar(
    CP_UTF8, 0, value.c_str(), -1, result.data(), size);
  if (!result.empty() && result.back() == L'\0') result.pop_back();
  return result;
}

std::string wideToUtf8(const std::wstring& value)
{
  if (value.empty()) return {};
  const int size = WideCharToMultiByte(
    CP_UTF8, 0, value.c_str(), -1, nullptr, 0,
    nullptr, nullptr);
  if (size <= 1) return {};
  std::string result(static_cast<std::size_t>(size), '\0');
  WideCharToMultiByte(
    CP_UTF8, 0, value.c_str(), -1, result.data(), size,
    nullptr, nullptr);
  if (!result.empty() && result.back() == '\0') result.pop_back();
  return result;
}

std::string moduleDirectory()
{
  HMODULE module = nullptr;
  if (!GetModuleHandleExW(
        GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
          GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
        reinterpret_cast<LPCWSTR>(&moduleDirectory), &module) ||
      !module) {
    return {};
  }
  std::wstring buffer(32768, L'\0');
  const DWORD length = GetModuleFileNameW(
    module, buffer.data(), static_cast<DWORD>(buffer.size()));
  if (length == 0 || length >= buffer.size()) return {};
  buffer.resize(length);
  return parentPath(wideToUtf8(buffer));
}

bool fileExists(const std::string& path)
{
  const std::wstring wide = utf8ToWide(path);
  if (wide.empty()) return false;
  const DWORD attributes = GetFileAttributesW(wide.c_str());
  return attributes != INVALID_FILE_ATTRIBUTES &&
    (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

std::string environmentValue(const char* name)
{
  if (!name || !*name) return {};
  const std::wstring wideName = utf8ToWide(name);
  const DWORD size = GetEnvironmentVariableW(
    wideName.c_str(), nullptr, 0);
  if (size <= 1) return {};
  std::wstring value(static_cast<std::size_t>(size), L'\0');
  const DWORD copied = GetEnvironmentVariableW(
    wideName.c_str(), value.data(), size);
  if (copied == 0 || copied >= size) return {};
  value.resize(copied);
  return wideToUtf8(value);
}

struct FfmpegLocation {
  std::string root;
  std::string avutil;
  std::string swresample;
  std::string avcodec;
  std::string avformat;
  std::string swscale;
};

FfmpegLocation locationAtRoot(const std::string& candidate)
{
  if (candidate.empty()) return {};
  std::array<std::string, 2> roots = {
    candidate, joinPath(candidate, "lib")
  };
  for (const std::string& root : roots) {
    const FfmpegLocation location{
      root,
      joinPath(root, "avutil-60.dll"),
      joinPath(root, "swresample-6.dll"),
      joinPath(root, "avcodec-62.dll"),
      joinPath(root, "avformat-62.dll"),
      joinPath(root, "swscale-9.dll")
    };
    if (fileExists(location.avutil) &&
        fileExists(location.avcodec) &&
        fileExists(location.avformat) &&
        fileExists(location.swscale)) {
      return location;
    }
  }
  return {};
}

FfmpegLocation locateFfmpeg()
{
  std::vector<std::string> roots;
  const std::string explicitRoot =
    environmentValue("CATLIVE_FFMPEG_RUNTIME");
  if (!explicitRoot.empty()) roots.push_back(explicitRoot);

  const std::string extensionDirectory = moduleDirectory();
  if (!extensionDirectory.empty()) {
    roots.push_back(joinPath(
      extensionDirectory, "CatLiveRuntime/FFmpeg"));
    roots.push_back(joinPath(
      extensionDirectory, "CatLiveRuntime/FFmpeg/win-x64"));
  }

  const std::string appData = environmentValue("APPDATA");
  if (!appData.empty()) {
    roots.push_back(joinPath(
      appData, "Hook Developer/CatLive/FFmpeg"));
  }

  for (const std::string& root : roots) {
    FfmpegLocation location = locationAtRoot(root);
    if (!location.avcodec.empty()) return location;
  }
  return {};
}

struct FfmpegApi {
  using Library = HMODULE;
  std::array<Library, 5> libraries{};

  int (*formatOpenInput)(
    AVFormatContext**, const char*, const AVInputFormat*,
    AVDictionary**) = nullptr;
  int (*formatFindStreamInfo)(AVFormatContext*, AVDictionary**) = nullptr;
  int (*findBestStream)(
    AVFormatContext*, AVMediaType, int, int,
    const AVCodec**, int) = nullptr;
  int (*readFrame)(AVFormatContext*, AVPacket*) = nullptr;
  int (*formatSeekFile)(
    AVFormatContext*, int, std::int64_t, std::int64_t,
    std::int64_t, int) = nullptr;
  decltype(&av_add_index_entry) addIndexEntry = nullptr;
  void (*formatCloseInput)(AVFormatContext**) = nullptr;

  const AVCodec* (*codecFindDecoder)(AVCodecID) = nullptr;
  const AVCodecHWConfig* (*codecGetHwConfig)(
    const AVCodec*, int) = nullptr;
  AVCodecContext* (*codecAllocContext)(const AVCodec*) = nullptr;
  int (*codecParametersToContext)(
    AVCodecContext*, const AVCodecParameters*) = nullptr;
  int (*codecOpen)(AVCodecContext*, const AVCodec*, AVDictionary**) = nullptr;
  int (*codecSendPacket)(AVCodecContext*, const AVPacket*) = nullptr;
  int (*codecReceiveFrame)(AVCodecContext*, AVFrame*) = nullptr;
  void (*codecFlushBuffers)(AVCodecContext*) = nullptr;
  void (*codecFreeContext)(AVCodecContext**) = nullptr;

  AVPacket* (*packetAlloc)() = nullptr;
  void (*packetUnref)(AVPacket*) = nullptr;
  void (*packetFree)(AVPacket**) = nullptr;
  AVFrame* (*frameAlloc)() = nullptr;
  int (*frameRef)(AVFrame*, const AVFrame*) = nullptr;
  void (*frameMoveRef)(AVFrame*, AVFrame*) = nullptr;
  void (*frameUnref)(AVFrame*) = nullptr;
  void (*frameFree)(AVFrame**) = nullptr;
  AVBufferRef* (*bufferRef)(const AVBufferRef*) = nullptr;
  void (*bufferUnref)(AVBufferRef**) = nullptr;
  AVHWDeviceType (*hwDeviceFindTypeByName)(const char*) = nullptr;
  int (*hwDeviceCreate)(
    AVBufferRef**, AVHWDeviceType, const char*, AVDictionary*, int) = nullptr;
  int (*hwFrameTransferData)(AVFrame*, const AVFrame*, int) = nullptr;

  SwsContext* (*swsGetCachedContext)(
    SwsContext*, int, int, AVPixelFormat,
    int, int, AVPixelFormat, int,
    SwsFilter*, SwsFilter*, const double*) = nullptr;
  int (*swsScale)(
    SwsContext*, const std::uint8_t* const[], const int[],
    int, int, std::uint8_t* const[], const int[]) = nullptr;
  void (*swsFreeContext)(SwsContext*) = nullptr;

  ~FfmpegApi() { unload(); }

  void unload()
  {
    for (auto iterator = libraries.rbegin();
         iterator != libraries.rend(); ++iterator) {
      if (!*iterator) continue;
      FreeLibrary(*iterator);
      *iterator = nullptr;
    }
  }

  void* symbol(const char* name) const
  {
    if (!name) return nullptr;
    for (auto iterator = libraries.rbegin();
         iterator != libraries.rend(); ++iterator) {
      if (!*iterator) continue;
      void* result = reinterpret_cast<void*>(
        GetProcAddress(*iterator, name));
      if (result) return result;
    }
    return nullptr;
  }

  template<typename T>
  bool bind(T& target, const char* name)
  {
    target = reinterpret_cast<T>(symbol(name));
    return target != nullptr;
  }

  bool loadLibrary(std::size_t index, const std::string& path)
  {
    if (path.empty()) return true;
    const std::wstring wide = utf8ToWide(path);
    if (wide.empty()) return false;
    libraries[index] = LoadLibraryExW(
      wide.c_str(), nullptr, LOAD_WITH_ALTERED_SEARCH_PATH);
    return libraries[index] != nullptr;
  }

  bool load()
  {
    const FfmpegLocation location = locateFfmpeg();
    if (location.avcodec.empty()) return false;
    if (!loadLibrary(0, location.avutil) ||
        (!location.swresample.empty() && fileExists(location.swresample) &&
         !loadLibrary(1, location.swresample)) ||
        !loadLibrary(2, location.avcodec) ||
        !loadLibrary(3, location.avformat) ||
        !loadLibrary(4, location.swscale)) {
      unload();
      return false;
    }

    const bool complete =
      bind(formatOpenInput, "avformat_open_input") &&
      bind(formatFindStreamInfo, "avformat_find_stream_info") &&
      bind(addIndexEntry, "av_add_index_entry") &&
      bind(findBestStream, "av_find_best_stream") &&
      bind(readFrame, "av_read_frame") &&
      bind(formatSeekFile, "avformat_seek_file") &&
      bind(formatCloseInput, "avformat_close_input") &&
      bind(codecFindDecoder, "avcodec_find_decoder") &&
      bind(codecGetHwConfig, "avcodec_get_hw_config") &&
      bind(codecAllocContext, "avcodec_alloc_context3") &&
      bind(codecParametersToContext, "avcodec_parameters_to_context") &&
      bind(codecOpen, "avcodec_open2") &&
      bind(codecSendPacket, "avcodec_send_packet") &&
      bind(codecReceiveFrame, "avcodec_receive_frame") &&
      bind(codecFlushBuffers, "avcodec_flush_buffers") &&
      bind(codecFreeContext, "avcodec_free_context") &&
      bind(packetAlloc, "av_packet_alloc") &&
      bind(packetUnref, "av_packet_unref") &&
      bind(packetFree, "av_packet_free") &&
      bind(frameAlloc, "av_frame_alloc") &&
      bind(frameRef, "av_frame_ref") &&
      bind(frameMoveRef, "av_frame_move_ref") &&
      bind(frameUnref, "av_frame_unref") &&
      bind(frameFree, "av_frame_free") &&
      bind(bufferRef, "av_buffer_ref") &&
      bind(bufferUnref, "av_buffer_unref") &&
      bind(hwDeviceFindTypeByName, "av_hwdevice_find_type_by_name") &&
      bind(hwDeviceCreate, "av_hwdevice_ctx_create") &&
      bind(hwFrameTransferData, "av_hwframe_transfer_data") &&
      bind(swsGetCachedContext, "sws_getCachedContext") &&
      bind(swsScale, "sws_scale") &&
      bind(swsFreeContext, "sws_freeContext");
    if (!complete) {
      unload();
      return false;
    }
    return true;
  }
};

double rationalToDouble(AVRational value)
{
  return value.den != 0
    ? static_cast<double>(value.num) /
        static_cast<double>(value.den)
    : 0.0;
}

std::string nativeMediaPath(const std::string& path)
{
  std::string native = path;
  std::replace(native.begin(), native.end(), '/', '\\');
  return native;
}

} // namespace

struct Decoder::Impl {
  struct Request {
    std::string path;
    std::string playbackKey;
    double sourceTime = 0.0;
    double playbackRate = 1.0;
    int requestedWidth = 2;
    int requestedHeight = 2;
    bool playing = false;
    std::uint64_t serial = 0;
    std::chrono::steady_clock::time_point sampledAt{};
  };

  FfmpegApi api;
  Decoder::FrameReadyCallback frameReady;
  std::mutex requestMutex;
  std::condition_variable requestChanged;
  std::thread worker;
  Request request;
  bool hasRequest = false;
  bool stopRequested = false;
  std::atomic<int> statusCode{0};

  std::mutex frameMutex;
  std::array<std::shared_ptr<std::vector<std::uint8_t>>, 4> framePool;
  std::size_t nextFramePoolIndex = 0;
  std::shared_ptr<const std::vector<std::uint8_t>> publishedPixels;
  std::string publishedPath;
  std::string publishedPlaybackKey;
  int publishedWidth = 0;
  int publishedHeight = 0;
  int publishedStride = 0;
  double publishedTimestamp = -1.0;
  std::uint64_t publishedSequence = 0;

  AVFormatContext* format = nullptr;
  AVCodecContext* codec = nullptr;
  AVPacket* packet = nullptr;
  AVFrame* decodedFrame = nullptr;
  AVFrame* displayFrame = nullptr;
  AVFrame* lookaheadFrame = nullptr;
  AVFrame* softwareFrame = nullptr;
  AVBufferRef* hardwareDevice = nullptr;
  AVPixelFormat hardwarePixelFormat = AV_PIX_FMT_NONE;
  SwsContext* scaler = nullptr;
#ifdef _WIN32
  Microsoft::WRL::ComPtr<ID3D11Device> gpuDevice;
  Microsoft::WRL::ComPtr<ID3D11DeviceContext> gpuContext;
  Microsoft::WRL::ComPtr<ID3D11VideoDevice> gpuVideoDevice;
  Microsoft::WRL::ComPtr<ID3D11VideoContext> gpuVideoContext;
  Microsoft::WRL::ComPtr<ID3D11VideoProcessorEnumerator>
    gpuProcessorEnumerator;
  Microsoft::WRL::ComPtr<ID3D11VideoProcessor> gpuProcessor;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> gpuOutputTexture;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> gpuReadbackTexture;
  Microsoft::WRL::ComPtr<ID3D11VideoProcessorOutputView>
    gpuOutputView;
  int gpuInputWidth = 0;
  int gpuInputHeight = 0;
  int gpuOutputWidth = 0;
  int gpuOutputHeight = 0;
#endif
  int videoStreamIndex = -1;
  AVStream* videoStream = nullptr;
  double timeBase = 0.0;
  double streamStart = 0.0;
  double nominalFrameDuration = 1.0 / 30.0;
  double displayTimestamp = -1.0;
  double lookaheadTimestamp = -1.0;
  double lastDecodedTimestamp = -1.0;
  bool draining = false;
  bool reachedEnd = false;
  std::string activePath;
  std::string activePlaybackKey;
  bool previousRequestValid = false;
  bool previousPlaying = false;
  double previousSourceTime = 0.0;
  double previousPlaybackRate = 1.0;
  std::chrono::steady_clock::time_point previousRequestAt{};
  // Durante Play os quadros avancam por uma deadline propria e sequencial.
  // A posicao recebida do REAPER serve apenas para detectar uma mudanca real
  // de transporte; jitter do timer da interface nunca escolhe/pula quadros.
  bool playbackSchedulerActive = false;
  std::chrono::steady_clock::time_point nextPlaybackFrameAt{};
  int convertedWidth = 0;
  int convertedHeight = 0;
  double convertedTimestamp = -1.0;

  explicit Impl(Decoder::FrameReadyCallback callback)
    : frameReady(std::move(callback))
  {
#ifdef _WIN32
    timeBeginPeriod(1);
#endif
    worker = std::thread([this]() { workerLoop(); });
  }

  ~Impl()
  {
    {
      std::lock_guard<std::mutex> lock(requestMutex);
      stopRequested = true;
    }
    requestChanged.notify_all();
    if (worker.joinable()) worker.join();
    closeMedia();
#ifdef _WIN32
    timeEndPeriod(1);
#endif
  }

  static AVPixelFormat selectHardwareFormat(
    AVCodecContext* context,
    const AVPixelFormat* formats)
  {
    auto* self = context
      ? static_cast<Impl*>(context->opaque) : nullptr;
    if (!formats) return AV_PIX_FMT_NONE;
    if (self && self->hardwarePixelFormat != AV_PIX_FMT_NONE) {
      for (const AVPixelFormat* item = formats;
           *item != AV_PIX_FMT_NONE; ++item) {
        if (*item == self->hardwarePixelFormat) return *item;
      }
    }
    return formats[0];
  }

  void clearPublished()
  {
    std::lock_guard<std::mutex> lock(frameMutex);
    publishedPixels.reset();
    publishedPath.clear();
    publishedPlaybackKey.clear();
    publishedWidth = 0;
    publishedHeight = 0;
    publishedStride = 0;
    publishedTimestamp = -1.0;
  }

#ifdef _WIN32
  void clearGpuProcessor()
  {
    gpuOutputView.Reset();
    gpuReadbackTexture.Reset();
    gpuOutputTexture.Reset();
    gpuProcessor.Reset();
    gpuProcessorEnumerator.Reset();
    gpuVideoContext.Reset();
    gpuVideoDevice.Reset();
    gpuContext.Reset();
    gpuDevice.Reset();
    gpuInputWidth = 0;
    gpuInputHeight = 0;
    gpuOutputWidth = 0;
    gpuOutputHeight = 0;
  }
#endif

  void closeMedia()
  {
#ifdef _WIN32
    clearGpuProcessor();
#endif
    if (scaler && api.swsFreeContext) api.swsFreeContext(scaler);
    scaler = nullptr;
    if (decodedFrame && api.frameFree) api.frameFree(&decodedFrame);
    if (displayFrame && api.frameFree) api.frameFree(&displayFrame);
    if (lookaheadFrame && api.frameFree) api.frameFree(&lookaheadFrame);
    if (softwareFrame && api.frameFree) api.frameFree(&softwareFrame);
    if (packet && api.packetFree) api.packetFree(&packet);
    if (codec && api.codecFreeContext) api.codecFreeContext(&codec);
    if (hardwareDevice && api.bufferUnref) api.bufferUnref(&hardwareDevice);
    if (format && api.formatCloseInput) api.formatCloseInput(&format);
    videoStreamIndex = -1;
    videoStream = nullptr;
    hardwarePixelFormat = AV_PIX_FMT_NONE;
    timeBase = 0.0;
    streamStart = 0.0;
    nominalFrameDuration = 1.0 / 30.0;
    displayTimestamp = -1.0;
    lookaheadTimestamp = -1.0;
    lastDecodedTimestamp = -1.0;
    draining = false;
    reachedEnd = false;
    activePath.clear();
    activePlaybackKey.clear();
    previousRequestValid = false;
    playbackSchedulerActive = false;
    nextPlaybackFrameAt = {};
    convertedWidth = 0;
    convertedHeight = 0;
    convertedTimestamp = -1.0;
  }

  bool configureHardware(const AVCodec* decoder)
  {
    constexpr const char* hardwareName = "d3d11va";
    const AVHWDeviceType deviceType =
      api.hwDeviceFindTypeByName(hardwareName);
    if (deviceType == AV_HWDEVICE_TYPE_NONE) return false;
    AVPixelFormat selected = AV_PIX_FMT_NONE;
    for (int index = 0;; ++index) {
      const AVCodecHWConfig* configuration =
        api.codecGetHwConfig(decoder, index);
      if (!configuration) break;
      if (configuration->device_type == deviceType &&
          (configuration->methods &
            AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) != 0) {
        selected = configuration->pix_fmt;
        break;
      }
    }
    if (selected == AV_PIX_FMT_NONE) return false;
    if (api.hwDeviceCreate(
          &hardwareDevice, deviceType, nullptr, nullptr, 0) < 0 ||
        !hardwareDevice) {
      if (hardwareDevice) api.bufferUnref(&hardwareDevice);
      return false;
    }
    hardwarePixelFormat = selected;
    codec->opaque = this;
    codec->get_format = &Impl::selectHardwareFormat;
    codec->hw_device_ctx = api.bufferRef(hardwareDevice);
    if (!codec->hw_device_ctx) {
      api.bufferUnref(&hardwareDevice);
      hardwarePixelFormat = AV_PIX_FMT_NONE;
      codec->opaque = nullptr;
      codec->get_format = nullptr;
      return false;
    }
    return true;
  }

  bool openMedia(const Request& current)
  {
    closeMedia();
    clearPublished();
    statusCode.store(1, std::memory_order_release);
    const std::string path = nativeMediaPath(current.path);
    if (api.formatOpenInput(
          &format, path.c_str(), nullptr, nullptr) < 0 || !format) {
      statusCode.store(-302, std::memory_order_release);
      closeMedia();
      return false;
    }
    if (api.formatFindStreamInfo(format, nullptr) < 0) {
      statusCode.store(-303, std::memory_order_release);
      closeMedia();
      return false;
    }
    const AVCodec* suggestedDecoder = nullptr;
    videoStreamIndex = api.findBestStream(
      format, AVMEDIA_TYPE_VIDEO, -1, -1,
      &suggestedDecoder, 0);
    if (videoStreamIndex < 0 ||
        videoStreamIndex >= static_cast<int>(format->nb_streams)) {
      statusCode.store(-303, std::memory_order_release);
      closeMedia();
      return false;
    }
    videoStream = format->streams[videoStreamIndex];
    if (!videoStream || !videoStream->codecpar) {
      statusCode.store(-303, std::memory_order_release);
      closeMedia();
      return false;
    }
    const AVCodec* decoder = suggestedDecoder
      ? suggestedDecoder
      : api.codecFindDecoder(videoStream->codecpar->codec_id);
    if (!decoder) {
      statusCode.store(-304, std::memory_order_release);
      closeMedia();
      return false;
    }
    codec = api.codecAllocContext(decoder);
    if (!codec ||
        api.codecParametersToContext(codec, videoStream->codecpar) < 0) {
      statusCode.store(-304, std::memory_order_release);
      closeMedia();
      return false;
    }
    configureHardware(decoder);
    if (api.codecOpen(codec, decoder, nullptr) < 0) {
      // Se o dispositivo recusou este perfil, reabre o mesmo decoder FFmpeg
      // em software. Nao ha troca para outro player nem outro relogio.
      api.codecFreeContext(&codec);
      if (hardwareDevice) api.bufferUnref(&hardwareDevice);
      hardwarePixelFormat = AV_PIX_FMT_NONE;
      codec = api.codecAllocContext(decoder);
      if (!codec ||
          api.codecParametersToContext(codec, videoStream->codecpar) < 0 ||
          api.codecOpen(codec, decoder, nullptr) < 0) {
        statusCode.store(-304, std::memory_order_release);
        closeMedia();
        return false;
      }
    }

    packet = api.packetAlloc();
    decodedFrame = api.frameAlloc();
    displayFrame = api.frameAlloc();
    lookaheadFrame = api.frameAlloc();
    softwareFrame = api.frameAlloc();
    if (!packet || !decodedFrame || !displayFrame ||
        !lookaheadFrame || !softwareFrame) {
      statusCode.store(-305, std::memory_order_release);
      closeMedia();
      return false;
    }
    timeBase = rationalToDouble(videoStream->time_base);
    if (!(timeBase > 0.0)) {
      statusCode.store(-303, std::memory_order_release);
      closeMedia();
      return false;
    }
    streamStart = videoStream->start_time != AV_NOPTS_VALUE
      ? static_cast<double>(videoStream->start_time) * timeBase
      : 0.0;
    const double averageRate = rationalToDouble(
      videoStream->avg_frame_rate);
    if (averageRate > 0.5 && averageRate < 1000.0) {
      nominalFrameDuration = 1.0 / averageRate;
    }
    activePath = current.path;
    activePlaybackKey = current.playbackKey;
    statusCode.store(1, std::memory_order_release);
    return true;
  }

  double timestampOf(const AVFrame* frame) const
  {
    if (!frame) return -1.0;
    std::int64_t timestamp = frame->best_effort_timestamp;
    if (timestamp == AV_NOPTS_VALUE) timestamp = frame->pts;
    if (timestamp == AV_NOPTS_VALUE) {
      return lastDecodedTimestamp >= 0.0
        ? lastDecodedTimestamp + nominalFrameDuration : 0.0;
    }
    return std::max(
      0.0, static_cast<double>(timestamp) * timeBase - streamStart);
  }

  bool seekTo(double sourceTime)
  {
    if (!format || !codec || !videoStream || timeBase <= 0.0) {
      return false;
    }
    const double absoluteSeconds =
      std::max(0.0, sourceTime) + streamStart;
    const double rawTimestamp = absoluteSeconds / timeBase;
    const std::int64_t timestamp = rawTimestamp >=
        static_cast<double>(std::numeric_limits<std::int64_t>::max())
      ? std::numeric_limits<std::int64_t>::max()
      : static_cast<std::int64_t>(std::llround(rawTimestamp));
    if (api.formatSeekFile(
          format, videoStreamIndex,
          std::numeric_limits<std::int64_t>::min(),
          timestamp,
          timestamp,
          AVSEEK_FLAG_BACKWARD) < 0) {
      return false;
    }
    api.codecFlushBuffers(codec);
    api.frameUnref(decodedFrame);
    api.frameUnref(displayFrame);
    api.frameUnref(lookaheadFrame);
    displayTimestamp = -1.0;
    lookaheadTimestamp = -1.0;
    lastDecodedTimestamp = -1.0;
    convertedTimestamp = -1.0;
    draining = false;
    reachedEnd = false;
    return true;
  }

  bool decodeNextFrame()
  {
    if (!format || !codec || !packet || !decodedFrame) return false;
    for (;;) {
      api.frameUnref(decodedFrame);
      const int received = api.codecReceiveFrame(codec, decodedFrame);
      if (received == 0) {
        lastDecodedTimestamp = timestampOf(decodedFrame);
        return true;
      }
      if (received == AVERROR_EOF) {
        reachedEnd = true;
        return false;
      }
      if (received != AVERROR(EAGAIN)) {
        reachedEnd = true;
        return false;
      }
      if (draining) {
        reachedEnd = true;
        return false;
      }

      const int readResult = api.readFrame(format, packet);
      if (readResult < 0) {
        api.codecSendPacket(codec, nullptr);
        draining = true;
        continue;
      }
      if (packet->stream_index != videoStreamIndex) {
        api.packetUnref(packet);
        continue;
      }
      const int sent = api.codecSendPacket(codec, packet);
      api.packetUnref(packet);
      if (sent < 0 && sent != AVERROR(EAGAIN)) {
        continue;
      }
    }
  }

  void moveDecodedTo(AVFrame* destination, double& timestamp)
  {
    api.frameUnref(destination);
    timestamp = timestampOf(decodedFrame);
    api.frameMoveRef(destination, decodedFrame);
  }

  bool chooseFrame(double target, bool forceSeek)
  {
    if (!codec || !displayFrame || !lookaheadFrame) return false;
    const double tolerance = std::max(
      0.0005, nominalFrameDuration * 0.08);
    if (forceSeek ||
        (displayTimestamp >= 0.0 &&
         target + tolerance < displayTimestamp) ||
        (lastDecodedTimestamp >= 0.0 &&
         target > lastDecodedTimestamp + 1.0)) {
      if (!seekTo(target)) return false;
    }

    if (lookaheadTimestamp >= 0.0 &&
        lookaheadTimestamp <= target + tolerance) {
      api.frameUnref(displayFrame);
      api.frameMoveRef(displayFrame, lookaheadFrame);
      displayTimestamp = lookaheadTimestamp;
      lookaheadTimestamp = -1.0;
    }

    int decodedCount = 0;
    while (decodedCount < 240) {
      if (displayTimestamp >= 0.0 &&
          lookaheadTimestamp > target + tolerance) {
        break;
      }
      if (!decodeNextFrame()) break;
      ++decodedCount;
      const double timestamp = timestampOf(decodedFrame);
      if (displayTimestamp < 0.0 || timestamp <= target + tolerance) {
        moveDecodedTo(displayFrame, displayTimestamp);
        continue;
      }
      moveDecodedTo(lookaheadFrame, lookaheadTimestamp);
      break;
    }

    // Antes do primeiro PTS, o primeiro quadro e a imagem correta da fonte.
    if (displayTimestamp < 0.0 && lookaheadTimestamp >= 0.0) {
      api.frameMoveRef(displayFrame, lookaheadFrame);
      displayTimestamp = lookaheadTimestamp;
      lookaheadTimestamp = -1.0;
    }
    return displayTimestamp >= 0.0 && displayFrame->width > 0 &&
      displayFrame->height > 0;
  }

  std::shared_ptr<std::vector<std::uint8_t>> acquirePixelBuffer(
    std::size_t byteCount)
  {
    for (std::size_t offset = 0; offset < framePool.size(); ++offset) {
      const std::size_t index =
        (nextFramePoolIndex + offset) % framePool.size();
      auto& candidate = framePool[index];
      if (!candidate || candidate.use_count() == 1) {
        if (!candidate) {
          candidate =
            std::make_shared<std::vector<std::uint8_t>>();
        }
        candidate->resize(byteCount);
        nextFramePoolIndex = (index + 1) % framePool.size();
        return candidate;
      }
    }
    auto replacement =
      std::make_shared<std::vector<std::uint8_t>>(byteCount);
    framePool[nextFramePoolIndex] = replacement;
    nextFramePoolIndex =
      (nextFramePoolIndex + 1) % framePool.size();
    return replacement;
  }

#ifdef _WIN32
  AVD3D11VADeviceContext* d3dHardwareContext() const
  {
    if (!hardwareDevice || !hardwareDevice->data) return nullptr;
    auto* deviceContext = reinterpret_cast<AVHWDeviceContext*>(
      hardwareDevice->data);
    return deviceContext
      ? static_cast<AVD3D11VADeviceContext*>(deviceContext->hwctx)
      : nullptr;
  }

  bool configureGpuProcessor(
    const AVFrame* frame,
    int outputWidth,
    int outputHeight)
  {
    AVD3D11VADeviceContext* hardware = d3dHardwareContext();
    if (!hardware || !hardware->device ||
        !hardware->device_context ||
        !hardware->video_device || !hardware->video_context ||
        !frame || frame->width <= 0 || frame->height <= 0) {
      return false;
    }
    if (gpuProcessorEnumerator && gpuProcessor &&
        gpuOutputTexture && gpuReadbackTexture && gpuOutputView &&
        gpuDevice.Get() == hardware->device &&
        gpuInputWidth == frame->width &&
        gpuInputHeight == frame->height &&
        gpuOutputWidth == outputWidth &&
        gpuOutputHeight == outputHeight) {
      return true;
    }

    clearGpuProcessor();
    gpuDevice = hardware->device;
    gpuContext = hardware->device_context;
    gpuVideoDevice = hardware->video_device;
    gpuVideoContext = hardware->video_context;

    D3D11_VIDEO_PROCESSOR_CONTENT_DESC content{};
    content.InputFrameFormat =
      D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
    const double frameRate = nominalFrameDuration > 0.000001
      ? 1.0 / nominalFrameDuration : 60.0;
    content.InputFrameRate.Numerator = static_cast<UINT>(std::max(
      1.0, std::round(frameRate * 1000.0)));
    content.InputFrameRate.Denominator = 1000;
    content.InputWidth = static_cast<UINT>(frame->width);
    content.InputHeight = static_cast<UINT>(frame->height);
    content.OutputFrameRate = content.InputFrameRate;
    content.OutputWidth = static_cast<UINT>(outputWidth);
    content.OutputHeight = static_cast<UINT>(outputHeight);
    content.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;
    if (FAILED(gpuVideoDevice->CreateVideoProcessorEnumerator(
          &content, gpuProcessorEnumerator.GetAddressOf())) ||
        !gpuProcessorEnumerator ||
        FAILED(gpuVideoDevice->CreateVideoProcessor(
          gpuProcessorEnumerator.Get(), 0,
          gpuProcessor.GetAddressOf())) ||
        !gpuProcessor) {
      clearGpuProcessor();
      return false;
    }

    D3D11_TEXTURE2D_DESC outputDescription{};
    outputDescription.Width = static_cast<UINT>(outputWidth);
    outputDescription.Height = static_cast<UINT>(outputHeight);
    outputDescription.MipLevels = 1;
    outputDescription.ArraySize = 1;
    outputDescription.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    outputDescription.SampleDesc.Count = 1;
    outputDescription.Usage = D3D11_USAGE_DEFAULT;
    outputDescription.BindFlags = D3D11_BIND_RENDER_TARGET;
    if (FAILED(gpuDevice->CreateTexture2D(
          &outputDescription, nullptr,
          gpuOutputTexture.GetAddressOf())) ||
        !gpuOutputTexture) {
      clearGpuProcessor();
      return false;
    }

    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC outputViewDescription{};
    outputViewDescription.ViewDimension =
      D3D11_VPOV_DIMENSION_TEXTURE2D;
    outputViewDescription.Texture2D.MipSlice = 0;
    if (FAILED(gpuVideoDevice->CreateVideoProcessorOutputView(
          gpuOutputTexture.Get(),
          gpuProcessorEnumerator.Get(),
          &outputViewDescription,
          gpuOutputView.GetAddressOf())) ||
        !gpuOutputView) {
      clearGpuProcessor();
      return false;
    }

    D3D11_TEXTURE2D_DESC readbackDescription = outputDescription;
    readbackDescription.Usage = D3D11_USAGE_STAGING;
    readbackDescription.BindFlags = 0;
    readbackDescription.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    if (FAILED(gpuDevice->CreateTexture2D(
          &readbackDescription, nullptr,
          gpuReadbackTexture.GetAddressOf())) ||
        !gpuReadbackTexture) {
      clearGpuProcessor();
      return false;
    }
    gpuInputWidth = frame->width;
    gpuInputHeight = frame->height;
    gpuOutputWidth = outputWidth;
    gpuOutputHeight = outputHeight;
    return true;
  }

  bool convertHardwareFrameToBgra(
    const AVFrame* frame,
    int outputWidth,
    int outputHeight,
    std::vector<std::uint8_t>& destination,
    int destinationStride)
  {
    if (!frame || !frame->data[0] ||
        !configureGpuProcessor(frame, outputWidth, outputHeight)) {
      return false;
    }
    AVD3D11VADeviceContext* hardware = d3dHardwareContext();
    if (!hardware) return false;
    auto* inputTexture = reinterpret_cast<ID3D11Texture2D*>(
      frame->data[0]);
    D3D11_TEXTURE2D_DESC inputDescription{};
    inputTexture->GetDesc(&inputDescription);
    const UINT arraySlice = static_cast<UINT>(
      reinterpret_cast<std::uintptr_t>(frame->data[1]));
    if (arraySlice >= std::max<UINT>(1, inputDescription.ArraySize)) {
      return false;
    }

    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC inputViewDescription{};
    inputViewDescription.FourCC = 0;
    inputViewDescription.ViewDimension =
      D3D11_VPIV_DIMENSION_TEXTURE2D;
    inputViewDescription.Texture2D.MipSlice = 0;
    inputViewDescription.Texture2D.ArraySlice = arraySlice;
    Microsoft::WRL::ComPtr<ID3D11VideoProcessorInputView> inputView;
    if (FAILED(gpuVideoDevice->CreateVideoProcessorInputView(
          inputTexture,
          gpuProcessorEnumerator.Get(),
          &inputViewDescription,
          inputView.GetAddressOf())) ||
        !inputView) {
      return false;
    }

    struct HardwareLock {
      AVD3D11VADeviceContext* context = nullptr;
      explicit HardwareLock(AVD3D11VADeviceContext* value)
        : context(value)
      {
        if (context && context->lock) {
          context->lock(context->lock_ctx);
        }
      }
      ~HardwareLock()
      {
        if (context && context->unlock) {
          context->unlock(context->lock_ctx);
        }
      }
    } lock(hardware);

    RECT sourceRectangle{0, 0, frame->width, frame->height};
    RECT destinationRectangle{0, 0, outputWidth, outputHeight};
    gpuVideoContext->VideoProcessorSetStreamFrameFormat(
      gpuProcessor.Get(), 0,
      D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
    gpuVideoContext->VideoProcessorSetStreamSourceRect(
      gpuProcessor.Get(), 0, TRUE, &sourceRectangle);
    gpuVideoContext->VideoProcessorSetStreamDestRect(
      gpuProcessor.Get(), 0, TRUE, &destinationRectangle);
    gpuVideoContext->VideoProcessorSetOutputTargetRect(
      gpuProcessor.Get(), TRUE, &destinationRectangle);
    gpuVideoContext->VideoProcessorSetStreamAutoProcessingMode(
      gpuProcessor.Get(), 0, TRUE);
    D3D11_VIDEO_PROCESSOR_STREAM stream{};
    stream.Enable = TRUE;
    stream.pInputSurface = inputView.Get();
    if (FAILED(gpuVideoContext->VideoProcessorBlt(
          gpuProcessor.Get(), gpuOutputView.Get(),
          0, 1, &stream))) {
      return false;
    }

    gpuContext->CopyResource(
      gpuReadbackTexture.Get(), gpuOutputTexture.Get());
    D3D11_MAPPED_SUBRESOURCE mapped{};
    const HRESULT mapResult = gpuContext->Map(
      gpuReadbackTexture.Get(), 0, D3D11_MAP_READ, 0, &mapped);
    if (FAILED(mapResult) || !mapped.pData ||
        mapped.RowPitch < static_cast<UINT>(destinationStride)) {
      if (SUCCEEDED(mapResult)) {
        gpuContext->Unmap(gpuReadbackTexture.Get(), 0);
      }
      return false;
    }
    const auto* source = static_cast<const std::uint8_t*>(
      mapped.pData);
    const std::size_t rowBytes = static_cast<std::size_t>(
      destinationStride);
    for (int row = 0; row < outputHeight; ++row) {
      std::memcpy(
        destination.data() +
          static_cast<std::size_t>(row) * rowBytes,
        source + static_cast<std::size_t>(row) * mapped.RowPitch,
        rowBytes);
    }
    gpuContext->Unmap(gpuReadbackTexture.Get(), 0);
    return true;
  }
#endif

  bool publishDisplayFrame(const Request& current)
  {
    if (!displayFrame || displayTimestamp < 0.0) return false;
    const AVFrame* source = displayFrame;
    if (!source || source->width <= 0 || source->height <= 0) {
      return false;
    }

    double displayAspect = static_cast<double>(source->width) /
      static_cast<double>(source->height);
    const AVRational aspect = source->sample_aspect_ratio;
    if (aspect.num > 0 && aspect.den > 0) {
      displayAspect *= rationalToDouble(aspect);
    }
    int outputWidth = std::max(2, current.requestedWidth);
    int outputHeight = std::max(2, current.requestedHeight);
    const double availableAspect =
      static_cast<double>(outputWidth) /
      static_cast<double>(outputHeight);
    if (availableAspect > displayAspect) {
      outputWidth = std::max(
        2, static_cast<int>(std::lround(
          static_cast<double>(outputHeight) * displayAspect)));
    } else {
      outputHeight = std::max(
        2, static_cast<int>(std::lround(
          static_cast<double>(outputWidth) / displayAspect)));
    }
    // Nao amplia alem da resolucao visivel da fonte. A janela ainda pode
    // apresentar em tela cheia, mas evita gastar CPU criando pixels que o
    // renderer apenas voltaria a copiar.
    if (outputWidth > source->width || outputHeight > source->height) {
      const double scale = std::min(
        static_cast<double>(source->width) /
          static_cast<double>(outputWidth),
        static_cast<double>(source->height) /
          static_cast<double>(outputHeight));
      outputWidth = std::max(
        2, static_cast<int>(std::floor(outputWidth * scale)));
      outputHeight = std::max(
        2, static_cast<int>(std::floor(outputHeight * scale)));
    }
    outputWidth &= ~1;
    outputHeight &= ~1;
    outputWidth = std::max(2, outputWidth);
    outputHeight = std::max(2, outputHeight);

    const bool sameFrame =
      std::abs(convertedTimestamp - displayTimestamp) < 0.000001 &&
      convertedWidth == outputWidth &&
      convertedHeight == outputHeight;
    if (sameFrame) {
      if (statusCode.load(std::memory_order_acquire) < 2) {
        statusCode.store(2, std::memory_order_release);
      }
      return true;
    }

    const int stride = outputWidth * 4;
    const std::size_t byteCount =
      static_cast<std::size_t>(stride) *
      static_cast<std::size_t>(outputHeight);
    auto pixels = acquirePixelBuffer(byteCount);
    bool converted = false;
#ifdef _WIN32
    if (hardwarePixelFormat != AV_PIX_FMT_NONE &&
        displayFrame->format == hardwarePixelFormat) {
      converted = convertHardwareFrameToBgra(
        displayFrame, outputWidth, outputHeight,
        *pixels, stride);
    }
#endif
    if (!converted) {
      if (hardwarePixelFormat != AV_PIX_FMT_NONE &&
          displayFrame->format == hardwarePixelFormat) {
        api.frameUnref(softwareFrame);
        if (api.hwFrameTransferData(
              softwareFrame, displayFrame, 0) < 0) {
          statusCode.store(-305, std::memory_order_release);
          return false;
        }
        source = softwareFrame;
      }
      scaler = api.swsGetCachedContext(
        scaler,
        source->width, source->height,
        static_cast<AVPixelFormat>(source->format),
        outputWidth, outputHeight, AV_PIX_FMT_BGRA,
        SWS_FAST_BILINEAR, nullptr, nullptr, nullptr);
      if (!scaler) {
        statusCode.store(-305, std::memory_order_release);
        return false;
      }
      std::uint8_t* destinationData[4] = {
        pixels->data(), nullptr, nullptr, nullptr
      };
      const int destinationStride[4] = {stride, 0, 0, 0};
      const int scaled = api.swsScale(
        scaler, source->data, source->linesize,
        0, source->height, destinationData, destinationStride);
      if (scaled != outputHeight) {
        statusCode.store(-305, std::memory_order_release);
        return false;
      }
    }

    {
      std::lock_guard<std::mutex> lock(frameMutex);
      publishedPixels = pixels;
      publishedPath = current.path;
      publishedPlaybackKey = current.playbackKey;
      publishedWidth = outputWidth;
      publishedHeight = outputHeight;
      publishedStride = stride;
      publishedTimestamp = displayTimestamp;
      ++publishedSequence;
    }
    convertedWidth = outputWidth;
    convertedHeight = outputHeight;
    convertedTimestamp = displayTimestamp;
    // 3 identifica o caminho D3D11 Video Processor; 2 continua sendo a
    // conversao swscale. Ambos representam quadro valido.
    statusCode.store(converted ? 3 : 2, std::memory_order_release);
    if (frameReady) frameReady();
    return true;
  }

  std::chrono::steady_clock::time_point playbackDeadlineForTimestamp(
    const Request& current,
    double timestamp,
    std::chrono::steady_clock::time_point fallbackAnchor = {}) const
  {
    using PlaybackClock = std::chrono::steady_clock;
    if (timestamp >= 0.0 &&
        current.sampledAt != PlaybackClock::time_point{}) {
      const double delay =
        (timestamp - current.sourceTime) /
        std::max(0.000001, current.playbackRate);
      return current.sampledAt +
        std::chrono::duration_cast<PlaybackClock::duration>(
          std::chrono::duration<double>(delay));
    }
    const auto anchor =
      fallbackAnchor != PlaybackClock::time_point{}
        ? fallbackAnchor : PlaybackClock::now();
    const double delay = nominalFrameDuration /
      std::max(0.000001, current.playbackRate);
    return anchor +
      std::chrono::duration_cast<PlaybackClock::duration>(
        std::chrono::duration<double>(std::max(0.001, delay)));
  }

  void scheduleNextPlaybackFrame(
    const Request& current,
    bool reanchorToTransport)
  {
    if (reanchorToTransport ||
        nextPlaybackFrameAt ==
          std::chrono::steady_clock::time_point{}) {
      nextPlaybackFrameAt = playbackDeadlineForTimestamp(
        current, lookaheadTimestamp);
    } else {
      // Depois do primeiro quadro, a cadencia vem dos PTS da midia.
      // Reancorar cada frame na amostra quantizada do transporte adiava um
      // quadro e logo liberava dois, causando a tremida observada.
      double mediaStep = nominalFrameDuration;
      if (lookaheadTimestamp >= 0.0 && displayTimestamp >= 0.0) {
        mediaStep = lookaheadTimestamp - displayTimestamp;
      }
      const double wallStep = std::max(
        0.001,
        mediaStep / std::max(0.000001, current.playbackRate));
      nextPlaybackFrameAt +=
        std::chrono::duration_cast<
          std::chrono::steady_clock::duration>(
            std::chrono::duration<double>(wallStep));
    }
    playbackSchedulerActive = true;
  }

  void advanceSequentialPlayback(const Request& current)
  {
    if (!playbackSchedulerActive || !current.playing ||
        !format || current.path != activePath ||
        current.playbackKey != activePlaybackKey) {
      playbackSchedulerActive = false;
      return;
    }

    bool advanced = false;
    if (lookaheadTimestamp >= 0.0) {
      api.frameUnref(displayFrame);
      api.frameMoveRef(displayFrame, lookaheadFrame);
      displayTimestamp = lookaheadTimestamp;
      lookaheadTimestamp = -1.0;
      advanced = true;
    } else if (decodeNextFrame()) {
      moveDecodedTo(displayFrame, displayTimestamp);
      advanced = true;
    }

    // Deixa exatamente um AVFrame pronto. Nunca percorre varios quadros para
    // alcancar um atraso momentaneo da interface.
    if (lookaheadTimestamp < 0.0 && decodeNextFrame()) {
      moveDecodedTo(lookaheadFrame, lookaheadTimestamp);
    }
    if (advanced) publishDisplayFrame(current);
    scheduleNextPlaybackFrame(current, false);
  }

  bool shouldSeek(const Request& current) const
  {
    if (!previousRequestValid) return current.sourceTime > 0.15;
    if (current.playbackKey != activePlaybackKey) return true;
    const auto now =
      current.sampledAt !=
        std::chrono::steady_clock::time_point{}
        ? current.sampledAt
        : std::chrono::steady_clock::now();
    const double elapsed = std::max(
      0.0, std::chrono::duration<double>(
        now - previousRequestAt).count());
    if (previousPlaying && current.playing) {
      if (std::abs(
            current.playbackRate - previousPlaybackRate) > 0.000001) {
        return true;
      }
      const double expected = elapsed * std::max(
        0.000001, previousPlaybackRate);
      const double actual =
        current.sourceTime - previousSourceTime;
      const double discontinuity = std::max(
        0.08, nominalFrameDuration * 4.0);
      return actual < -0.01 ||
        std::abs(actual - expected) > discontinuity;
    }
    if (!previousPlaying && current.playing && displayTimestamp >= 0.0 &&
        current.sourceTime >= displayTimestamp &&
        current.sourceTime - displayTimestamp <= std::max(0.08, nominalFrameDuration * 2.0)) {
      // The prepared frame is already decoded. Advance from it instead of
      // seeking back to a keyframe on the first playing request.
      return false;
    }
    if (previousPlaying != current.playing) {
      // Stop e Play precisam sempre acordar exatamente no cursor atual.
      return std::abs(current.sourceTime - displayTimestamp) >
        nominalFrameDuration * 0.45;
    }
    const double movement =
      current.sourceTime - previousSourceTime;
    return movement < -0.005 || movement > 0.75;
  }

  void applyRequest(const Request& current)
  {
    if (current.path.empty() || current.playbackKey.empty()) {
      closeMedia();
      clearPublished();
      statusCode.store(0, std::memory_order_release);
      return;
    }
    if (!format || current.path != activePath) {
      if (!openMedia(current)) return;
    }
    const bool identityChanged =
      current.playbackKey != activePlaybackKey;
    const bool forceSeek = identityChanged || shouldSeek(current);
    if (identityChanged) {
      activePlaybackKey = current.playbackKey;
      clearPublished();
    }
    if (forceSeek) {
      statusCode.store(1, std::memory_order_release);
    }
    const bool startContinuousPlayback =
      current.playing &&
      (!previousRequestValid || !previousPlaying ||
       !playbackSchedulerActive || forceSeek);
    if (current.playing) {
      if (startContinuousPlayback) {
        if (chooseFrame(current.sourceTime, forceSeek)) {
          publishDisplayFrame(current);
          scheduleNextPlaybackFrame(current, true);
        }
      } else {
        // Durante a reproducao a posicao recebida serve apenas para detectar
        // seek. Esta chamada barata tambem reconverte o quadro atual se a
        // janela mudou de tamanho, sem avancar o video.
        publishDisplayFrame(current);
      }
    } else {
      playbackSchedulerActive = false;
      nextPlaybackFrameAt = {};
      if (chooseFrame(current.sourceTime, forceSeek)) {
        publishDisplayFrame(current);
      }
    }
    previousRequestValid = true;
    previousPlaying = current.playing;
    previousSourceTime = current.sourceTime;
    previousPlaybackRate = current.playbackRate;
    previousRequestAt = current.sampledAt !=
        std::chrono::steady_clock::time_point{}
      ? current.sampledAt : std::chrono::steady_clock::now();
  }

  void workerLoop()
  {
#ifdef _WIN32
    SetThreadPriority(
      GetCurrentThread(), THREAD_PRIORITY_ABOVE_NORMAL);
#endif
    if (!api.load()) {
      statusCode.store(-300, std::memory_order_release);
      return;
    }
    std::uint64_t handledSerial = 0;
    for (;;) {
      Request current;
      bool hasChangedRequest = false;
      {
        std::unique_lock<std::mutex> lock(requestMutex);
        const auto changed = [&]() {
          return stopRequested ||
            (hasRequest && request.serial != handledSerial);
        };
        if (playbackSchedulerActive &&
            nextPlaybackFrameAt !=
              std::chrono::steady_clock::time_point{}) {
          requestChanged.wait_until(
            lock, nextPlaybackFrameAt, changed);
        } else {
          requestChanged.wait(lock, changed);
        }
        if (stopRequested) break;
        if (hasRequest && request.serial != handledSerial) {
          current = request;
          handledSerial = current.serial;
          hasChangedRequest = true;
        }
      }
      if (hasChangedRequest) applyRequest(current);

      if (playbackSchedulerActive &&
          std::chrono::steady_clock::now() >=
            nextPlaybackFrameAt) {
        Request latest;
        bool haveLatest = false;
        {
          std::lock_guard<std::mutex> lock(requestMutex);
          if (hasRequest && request.serial == handledSerial) {
            latest = request;
            haveLatest = true;
          }
        }
        if (haveLatest) advanceSequentialPlayback(latest);
      }
    }
    closeMedia();
  }

  bool frameAt(
    const std::string& path,
    const std::string& playbackKey,
    double sourceTime,
    bool playing,
    double playbackRate,
    int requestedWidth,
    int requestedHeight,
    std::chrono::steady_clock::time_point sourceSampledAt,
    DecodedFrame& output)
  {
    output = {};
    if (path.empty() || playbackKey.empty()) return false;
    bool wakeWorker = false;
    {
      std::lock_guard<std::mutex> lock(requestMutex);
      const auto now =
        sourceSampledAt !=
          std::chrono::steady_clock::time_point{}
          ? sourceSampledAt
          : std::chrono::steady_clock::now();
      const double nextSourceTime = std::max(0.0, sourceTime);
      const double nextPlaybackRate = std::max(0.000001, playbackRate);
      const int nextWidth = std::max(2, requestedWidth);
      const int nextHeight = std::max(2, requestedHeight);

      wakeWorker = !hasRequest ||
        request.path != path ||
        request.playbackKey != playbackKey ||
        request.playing != playing ||
        std::abs(request.playbackRate - nextPlaybackRate) > 0.000001 ||
        request.requestedWidth != nextWidth ||
        request.requestedHeight != nextHeight;

      if (!wakeWorker && playing) {
        // A posicao do REAPER continua sendo amostrada para reconhecer seek,
        // mas o movimento normal do transporte nao acorda a thread do video.
        // Assim a decodificacao segue somente as deadlines dos proprios
        // quadros, como uma reproducao comum.
        const double elapsed = std::max(
          0.0, std::chrono::duration<double>(
            now - request.sampledAt).count());
        const double expected = elapsed * request.playbackRate;
        const double actual = nextSourceTime - request.sourceTime;
        wakeWorker = actual < -0.01 ||
          std::abs(actual - expected) > 0.08;
      } else if (!wakeWorker && !playing) {
        // Parado, qualquer reposicionamento real do cursor deve buscar e
        // publicar imediatamente o quadro correspondente.
        wakeWorker = std::abs(
          nextSourceTime - request.sourceTime) > 0.0005;
      }

      request.path = path;
      request.playbackKey = playbackKey;
      request.sourceTime = nextSourceTime;
      request.playing = playing;
      request.playbackRate = nextPlaybackRate;
      request.requestedWidth = nextWidth;
      request.requestedHeight = nextHeight;
      request.sampledAt = now;
      if (wakeWorker) ++request.serial;
      hasRequest = true;
    }
    if (wakeWorker) requestChanged.notify_one();

    std::lock_guard<std::mutex> lock(frameMutex);
    if (!publishedPixels || publishedPath != path ||
        publishedPlaybackKey != playbackKey ||
        publishedWidth <= 0 || publishedHeight <= 0 ||
        publishedStride < publishedWidth * 4) {
      return false;
    }
    output.storage = publishedPixels;
    output.pixels = publishedPixels->data();
    output.width = publishedWidth;
    output.height = publishedHeight;
    output.stride = publishedStride;
    output.timestamp = publishedTimestamp;
    output.sequence = publishedSequence;
    return true;
  }

  void reset()
  {
    {
      std::lock_guard<std::mutex> lock(requestMutex);
      request = Request{};
      request.playbackKey = "__reset__";
      ++request.serial;
      hasRequest = true;
    }
    clearPublished();
    requestChanged.notify_one();
  }
};

Decoder::Decoder(FrameReadyCallback frameReady)
  : impl_(std::make_unique<Impl>(std::move(frameReady))) {}

Decoder::~Decoder() = default;

bool Decoder::frameAt(
  const std::string& utf8Path,
  const std::string& playbackKey,
  double sourceTime,
  bool playing,
  double playbackRate,
  int requestedWidth,
  int requestedHeight,
  DecodedFrame& output)
{
  return impl_ && impl_->frameAt(
    utf8Path, playbackKey, sourceTime, playing, playbackRate,
    requestedWidth, requestedHeight,
    std::chrono::steady_clock::now(), output);
}

bool Decoder::frameAt(
  const std::string& utf8Path,
  const std::string& playbackKey,
  double sourceTime,
  bool playing,
  double playbackRate,
  int requestedWidth,
  int requestedHeight,
  std::chrono::steady_clock::time_point sourceSampledAt,
  DecodedFrame& output)
{
  return impl_ && impl_->frameAt(
    utf8Path, playbackKey, sourceTime, playing, playbackRate,
    requestedWidth, requestedHeight, sourceSampledAt, output);
}

void Decoder::reset()
{
  if (impl_) impl_->reset();
}

int Decoder::status() const
{
  return impl_
    ? impl_->statusCode.load(std::memory_order_acquire) : -399;
}

} // namespace vshook_video

namespace catlive {
namespace {

const vshook_video::FfmpegApi& mpegFunctions()
{
  static const auto functions = [] {
    auto api = std::make_unique<vshook_video::FfmpegApi>();
    if (!api->load()) throw std::runtime_error("Runtime FFmpeg indisponível.");
    return api;
  }();
  return *functions;
}

struct FFmpegInput {
  const vshook_video::FfmpegApi& api = mpegFunctions();
  AVFormatContext* format = nullptr;

  bool audioHeaderComplete = false;

  explicit FFmpegInput(const File& file, bool allowAudioHeader = false)
  {
    const auto path = utf8(file.getFullPathName());
    if (api.formatOpenInput(&format, path.c_str(), nullptr, nullptr) >= 0) {
      if (allowAudioHeader && format->nb_streams == 1) {
        const auto* stream = format->streams[0];
        const auto* params = stream->codecpar;
        // These containers supply codec setup and the exact stream clock in the header.
        audioHeaderComplete = params->codec_type == AVMEDIA_TYPE_AUDIO &&
            (params->codec_id == AV_CODEC_ID_AAC || params->codec_id == AV_CODEC_ID_OPUS ||
             params->codec_id == AV_CODEC_ID_ALAC) &&
            params->sample_rate > 0 && params->ch_layout.nb_channels > 0 && params->extradata_size > 0 &&
            stream->duration > 0 && stream->time_base.num > 0 && stream->time_base.den > 0;
      }
      if (audioHeaderComplete || api.formatFindStreamInfo(format, nullptr) >= 0) return;
    }
    api.formatCloseInput(&format);
    throw std::runtime_error("Não foi possível ler o arquivo MPEG.");
  }

  ~FFmpegInput() { api.formatCloseInput(&format); }
  int bestStream(AVMediaType type, const AVCodec** decoder = nullptr) const
  {
    return api.findBestStream(format, type, -1, -1, decoder, 0);
  }

  double duration() const
  {
    return format->duration > 0 ? double(format->duration) / AV_TIME_BASE : 0.;
  }
};

} // namespace

struct ExportVideoFrames::Impl {
  FFmpegInput input;
  const vshook_video::FfmpegApi& api = input.api;
  AVStream* stream = nullptr;
  AVCodecContext* codec = nullptr;
  AVPacket* packet = nullptr;
  AVFrame* decoded = nullptr;
  AVFrame* current = nullptr;
  AVFrame* upcoming = nullptr;
  SwsContext* scaler = nullptr;
  int streamIndex = -1;
  double timeBase = 0, streamStart = 0, rate = 30;
  double currentTime = -1, upcomingTime = -1, position = 0, lastTime = -1;
  bool started = false, draining = false, ended = false;

  explicit Impl(const File& file) : input(file)
  {
    // A cover picture is not the video (see inspectFFmpegMedia).
    for (unsigned i = 0; i < input.format->nb_streams; ++i) {
      const auto* candidate = input.format->streams[i];
      if (candidate->codecpar->codec_type == AVMEDIA_TYPE_VIDEO &&
          !(candidate->disposition & AV_DISPOSITION_ATTACHED_PIC)) { streamIndex = int(i); break; }
    }
    if (streamIndex < 0) throw std::runtime_error("O vídeo não pôde ser lido.");
    stream = input.format->streams[streamIndex];
    const AVCodec* decoder = api.codecFindDecoder(stream->codecpar->codec_id);
    codec = decoder ? api.codecAllocContext(decoder) : nullptr;
    if (!codec || api.codecParametersToContext(codec, stream->codecpar) < 0 || api.codecOpen(codec, decoder, nullptr) < 0) {
      release();
      throw std::runtime_error("O vídeo não pôde ser decodificado.");
    }
    packet = api.packetAlloc(); decoded = api.frameAlloc(); current = api.frameAlloc(); upcoming = api.frameAlloc();
    if (!packet || !decoded || !current || !upcoming) { release(); throw std::runtime_error("Memória insuficiente para o vídeo."); }
    timeBase = av_q2d(stream->time_base);
    if (!(timeBase > 0)) { release(); throw std::runtime_error("O vídeo não pôde ser lido."); }
    streamStart = stream->start_time != AV_NOPTS_VALUE ? double(stream->start_time) * timeBase : 0.;
    const double average = av_q2d(stream->avg_frame_rate);
    if (average > 0.5 && average < 1000) rate = average;
  }
  ~Impl() { release(); }
  void release()
  {
    if (scaler) api.swsFreeContext(scaler);
    scaler = nullptr;
    if (upcoming) api.frameFree(&upcoming);
    if (current) api.frameFree(&current);
    if (decoded) api.frameFree(&decoded);
    if (packet) api.packetFree(&packet);
    if (codec) api.codecFreeContext(&codec);
  }
  double timestampOf(const AVFrame* frame) const
  {
    std::int64_t stamp = frame->best_effort_timestamp;
    if (stamp == AV_NOPTS_VALUE) stamp = frame->pts;
    if (stamp == AV_NOPTS_VALUE) return lastTime >= 0 ? lastTime + 1. / rate : 0.;
    return std::max(0., double(stamp) * timeBase - streamStart);
  }
  bool seek(double source)
  {
    const auto stamp = std::int64_t(std::llround((std::max(0., source) + streamStart) / timeBase));
    if (api.formatSeekFile(input.format, streamIndex, std::numeric_limits<std::int64_t>::min(), stamp, stamp, AVSEEK_FLAG_BACKWARD) < 0 &&
        api.formatSeekFile(input.format, streamIndex, std::numeric_limits<std::int64_t>::min(), 0, 0, AVSEEK_FLAG_BACKWARD) < 0)
      return false;
    api.codecFlushBuffers(codec);
    api.frameUnref(current); api.frameUnref(upcoming);
    currentTime = upcomingTime = lastTime = -1;
    draining = ended = false;
    position = source;
    return true;
  }
  // Decodes the next frame into `upcoming`.
  bool decodeNext()
  {
    for (;;) {
      api.frameUnref(decoded);
      const int received = api.codecReceiveFrame(codec, decoded);
      if (received == 0) {
        lastTime = timestampOf(decoded);
        api.frameUnref(upcoming); api.frameMoveRef(upcoming, decoded);
        upcomingTime = lastTime;
        return true;
      }
      if (received != AVERROR(EAGAIN) || draining) { ended = true; return false; }
      if (api.readFrame(input.format, packet) < 0) { api.codecSendPacket(codec, nullptr); draining = true; continue; }
      if (packet->stream_index == streamIndex) api.codecSendPacket(codec, packet);
      api.packetUnref(packet);
    }
  }
  const AVFrame* frameAt(double source)
  {
    const double shown = currentTime >= 0 ? currentTime : position;
    if (!started || source < shown - 0.0001 || source > shown + 3) {
      if (!seek(std::max(0., source - 0.1))) return nullptr;
      started = true;
    }
    for (;;) {
      if (upcomingTime < 0 && !ended && !decodeNext()) break;
      if (upcomingTime < 0 || upcomingTime > source + 0.0005) break;
      api.frameUnref(current); api.frameMoveRef(current, upcoming);
      currentTime = upcomingTime; upcomingTime = -1;
    }
    if (currentTime >= 0) return current;
    return upcomingTime >= 0 ? upcoming : nullptr;
  }
};

ExportVideoFrames::ExportVideoFrames(const File& file) : impl(std::make_unique<Impl>(file)) {}
ExportVideoFrames::~ExportVideoFrames() = default;
int ExportVideoFrames::width() const
{
  const auto* params = impl->stream->codecpar;
  const double aspect = av_q2d(params->sample_aspect_ratio);
  return aspect > 0.1 && aspect < 10 ? int(std::lround(params->width * aspect)) : params->width;
}
int ExportVideoFrames::height() const { return impl->stream->codecpar->height; }
double ExportVideoFrames::frameRate() const { return impl->rate; }
bool ExportVideoFrames::draw(double sourceSeconds, juce::Image& target, juce::Rectangle<int> area)
{
  area = area.getIntersection(target.getBounds());
  if (area.isEmpty()) return false;
  const AVFrame* frame = impl->frameAt(sourceSeconds);
  if (!frame || frame->width <= 0 || frame->height <= 0) return false;
  auto& api = impl->api;
  impl->scaler = api.swsGetCachedContext(impl->scaler, frame->width, frame->height, AVPixelFormat(frame->format),
      area.getWidth(), area.getHeight(), AV_PIX_FMT_BGRA, SWS_BILINEAR, nullptr, nullptr, nullptr);
  if (!impl->scaler) return false;
  Image::BitmapData pixels(target, area.getX(), area.getY(), area.getWidth(), area.getHeight(), Image::BitmapData::writeOnly);
  std::uint8_t* destination[4] = {pixels.data, nullptr, nullptr, nullptr};
  const int stride[4] = {pixels.lineStride, 0, 0, 0};
  return api.swsScale(impl->scaler, frame->data, frame->linesize, 0, frame->height, destination, stride) == area.getHeight();
}

namespace {
class FFmpegAudioReader final : public AudioFormatReader {
  FFmpegInput input;
  std::shared_ptr<const OggOpusSeekIndex> opusIndex;
  struct DecodeState {
    const vshook_video::FfmpegApi& api;
    AVCodecContext* codec = nullptr;
    AVPacket* packet = nullptr;
    AVFrame* frame = nullptr;

    ~DecodeState()
    {
      api.frameFree(&frame);
      api.packetFree(&packet);
      api.codecFreeContext(&codec);
    }
  } decode{input.api};

  AVStream* stream = nullptr;
  int audioIndex = -1;
  double timeBase = 0., presentationStart = 0.;
  int64 frameStart = 0, nextFrameStart = 0, nextRead = 0;
  int64 discardOpusBefore = AV_NOPTS_VALUE;
  bool draining = false, ended = false;

public:
  FFmpegAudioReader(const File& file, std::shared_ptr<const OggOpusSeekIndex> index)
      : AudioFormatReader(nullptr, "FFmpeg"), input(file, file.hasFileExtension("m4a;m4b;m4r;opus")),
        opusIndex(std::move(index))
  {
    const AVCodec* decoder = nullptr;
    audioIndex = input.bestStream(AVMEDIA_TYPE_AUDIO, &decoder);
    if (audioIndex < 0 || !decoder) throw std::runtime_error("MPEG sem áudio compatível.");
    stream = input.format->streams[audioIndex];
    const auto& api = input.api;
    decode.packet = api.packetAlloc();
    decode.frame = api.frameAlloc();
    if (!decode.packet || !decode.frame || !openCodec(decoder))
      throw std::runtime_error("Não foi possível abrir o áudio MPEG.");

    timeBase = vshook_video::rationalToDouble(stream->time_base);
    const auto videoIndex = input.bestStream(AVMEDIA_TYPE_VIDEO);
    const auto* reference = videoIndex >= 0 ? input.format->streams[videoIndex] : stream;
    // Use the same presentation origin as the video window, including PS files
    // whose first MPEG timestamp is far from zero.
    if (reference->start_time != AV_NOPTS_VALUE)
      presentationStart = reference->start_time * vshook_video::rationalToDouble(reference->time_base);
    sampleRate = decode.codec->sample_rate;
    const int channels = decode.codec->ch_layout.nb_channels;
    const double duration = input.audioHeaderComplete ? stream->duration * timeBase : input.duration();
    if (!(sampleRate > 0.) || channels <= 0 || channels > 128 || !(timeBase > 0.) || !(duration > 0.) ||
        duration >= double(std::numeric_limits<int64>::max()) / sampleRate)
      throw std::runtime_error("Formato de áudio MPEG inválido.");
    numChannels = unsigned(channels);
    lengthInSamples = int64(std::llround(duration * sampleRate));
    if (input.audioHeaderComplete && stream->codecpar->codec_id == AV_CODEC_ID_OPUS &&
        std::strcmp(input.format->iformat->name, "ogg") == 0)
      lengthInSamples -= std::clamp<int64>(stream->codecpar->initial_padding, 0, lengthInSamples);
    bitsPerSample = 32;
    usesFloatingPointData = true;
  }

  bool readSamples(int* const* destinations, int channels, int offset, int64 first, int count) override
  {
    for (int ch = 0; ch < channels; ++ch)
      if (destinations[ch]) FloatVectorOperations::clear(reinterpret_cast<float*>(destinations[ch]) + offset, count);
    if (first != nextRead && !seek(first)) { nextRead = -1; return false; }

    int copied = 0;
    while (copied < count) {
      const int64 position = first + copied;
      if (decode.frame->nb_samples == 0 || position >= frameStart + decode.frame->nb_samples) {
        if (!readFrame()) { nextRead = -1; return false; }
        if (ended) break;
        continue;
      }
      if (position < frameStart) {
        copied += int(std::min<int64>(count - copied, frameStart - position));
        continue;
      }
      const int frameOffset = int(position - frameStart);
      const int available = std::min(count - copied, decode.frame->nb_samples - frameOffset);
      if (!copySamples(destinations, channels, offset + copied, frameOffset, available)) {
        nextRead = -1;
        return false;
      }
      copied += available;
    }
    nextRead = first + count;
    return true;
  }

private:
  bool openCodec(const AVCodec* decoder)
  {
    auto& api = input.api;
    auto* codec = api.codecAllocContext(decoder);
    if (!codec) return false;
    if (api.codecParametersToContext(codec, stream->codecpar) >= 0) {
      if (input.audioHeaderComplete) codec->pkt_timebase = stream->time_base;
      if (api.codecOpen(codec, decoder, nullptr) >= 0) {
        api.codecFreeContext(&decode.codec);
        decode.codec = codec;
        return true;
      }
    }
    api.codecFreeContext(&codec);
    return false;
  }

  bool seek(int64 sample)
  {
    const bool opus = stream->codecpar->codec_id == AV_CODEC_ID_OPUS;
    const double start = std::max(0., sample / sampleRate - (opus ? .24 : .15));
    const auto timestamp = int64(std::llround((presentationStart + start) / timeBase));
    auto seekTimestamp = timestamp;
    // MP4 edit lists can place the AAC priming packet before presentation zero.
    if (start == 0 && input.audioHeaderComplete && stream->codecpar->codec_id == AV_CODEC_ID_AAC)
      seekTimestamp -= int64(std::ceil(std::max(1024, decode.codec->frame_size) / (sampleRate * timeBase)));
    if (opus && opusIndex && stream->time_base.num == 1 && stream->time_base.den == 48000 &&
        stream->start_time == 0 && std::strcmp(input.format->iformat->name, "ogg") == 0) {
      const auto& pages = opusIndex->pages;
      const auto upper = std::upper_bound(pages.begin(), pages.end(), timestamp,
          [](int64 t, const OggOpusSeekIndex::Entry& e) { return t < e.sample; });
      if (upper != pages.begin()) {
        const auto& page = *std::prev(upper);
        if (input.api.addIndexEntry(stream, page.offset, page.sample, 0, 0, AVINDEX_KEYFRAME) >= 0)
          seekTimestamp = page.sample;
      }
    }
    const auto seekTo = [&](int64 t) {
      return input.api.formatSeekFile(input.format, audioIndex, std::numeric_limits<int64>::min(), t, t, 0) >= 0;
    };
    if (!seekTo(seekTimestamp) && (seekTimestamp == timestamp || !seekTo(timestamp))) return false;
    // Ogg seeks to a page boundary. Decode 240 ms of history to settle the
    // predictor before an attack. Skip older complete packets on the page.
    discardOpusBefore = opus && start > 0 ? timestamp : AV_NOPTS_VALUE;
    // Rewinding AAC to its priming packet must start with the same overlap
    // and perceptual noise state as the first, sequential decode.
    if (start == 0 && input.audioHeaderComplete && stream->codecpar->codec_id == AV_CODEC_ID_AAC) {
      if (!openCodec(decode.codec->codec)) return false;
    } else {
      input.api.codecFlushBuffers(decode.codec);
    }
    input.api.frameUnref(decode.frame);
    draining = ended = false;
    nextFrameStart = int64(std::llround(start * sampleRate));
    return true;
  }

  bool readFrame()
  {
    if (ended) return true;
    const auto& api = input.api;
    api.frameUnref(decode.frame);
    for (;;) {
      const int result = api.codecReceiveFrame(decode.codec, decode.frame);
      if (result >= 0) {
        if (decode.frame->nb_samples <= 0 || decode.frame->sample_rate != sampleRate ||
            decode.frame->ch_layout.nb_channels != int(numChannels)) return false;
        const auto timestamp = decode.frame->best_effort_timestamp;
        frameStart = timestamp == AV_NOPTS_VALUE ? nextFrameStart :
            int64(std::llround((timestamp * timeBase - presentationStart) * sampleRate));
        nextFrameStart = frameStart + decode.frame->nb_samples;
        return true;
      }
      if (result == AVERROR_EOF) { ended = true; return true; }
      if ((result != AVERROR(EAGAIN) && result != AVERROR_INVALIDDATA) || draining) return false;
      int packetResult;
      do {
        api.packetUnref(decode.packet);
        packetResult = api.readFrame(input.format, decode.packet);
      } while (packetResult >= 0 && (decode.packet->stream_index != audioIndex ||
               (discardOpusBefore != AV_NOPTS_VALUE && decode.packet->pts != AV_NOPTS_VALUE &&
                decode.packet->duration > 0 &&
                decode.packet->pts <= discardOpusBefore - decode.packet->duration)));
      discardOpusBefore = AV_NOPTS_VALUE;

      if (packetResult < 0 && packetResult != AVERROR_EOF) return false;
      draining = packetResult == AVERROR_EOF;
      const int sent = api.codecSendPacket(decode.codec, draining ? nullptr : decode.packet);
      api.packetUnref(decode.packet);
      // A program-stream seek can land in the middle of an MP2 packet.
      // Resume at the next complete packet within the preroll.
      if (sent < 0 && sent != AVERROR_EOF && sent != AVERROR_INVALIDDATA) return false;
    }
  }

  template<class Sample>
  bool copyPCM(int* const* destinations, int channels, int offset, int first, int count, bool planar) const
  {
    const int stride = planar ? 1 : int(numChannels);
    for (int ch = 0; ch < std::min(channels, int(numChannels)); ++ch) {
      if (!destinations[ch]) continue;
      const auto* data = reinterpret_cast<const Sample*>(decode.frame->extended_data[planar ? ch : 0]);
      if (!data) return false;
      data += first * stride + (planar ? 0 : ch);
      auto* output = reinterpret_cast<float*>(destinations[ch]) + offset;
      for (int i = 0; i < count; ++i) {
        const Sample value = data[i * stride];
        if constexpr (std::is_floating_point_v<Sample>) output[i] = float(value);
        else if constexpr (std::is_unsigned_v<Sample>) output[i] = (int(value) - 128) / 128.f;
        else output[i] = float(double(value) * std::ldexp(1., -std::numeric_limits<Sample>::digits));
      }
    }
    return true;
  }

  bool copySamples(int* const* destinations, int channels, int offset, int first, int count) const
  {
    const int format = decode.frame->format;
    switch (format) {
    case AV_SAMPLE_FMT_U8: case AV_SAMPLE_FMT_U8P:
      return copyPCM<std::uint8_t>(destinations, channels, offset, first, count, format == AV_SAMPLE_FMT_U8P);
    case AV_SAMPLE_FMT_S16: case AV_SAMPLE_FMT_S16P:
      return copyPCM<std::int16_t>(destinations, channels, offset, first, count, format == AV_SAMPLE_FMT_S16P);
    case AV_SAMPLE_FMT_S32: case AV_SAMPLE_FMT_S32P:
      return copyPCM<std::int32_t>(destinations, channels, offset, first, count, format == AV_SAMPLE_FMT_S32P);
    case AV_SAMPLE_FMT_S64: case AV_SAMPLE_FMT_S64P:
      return copyPCM<std::int64_t>(destinations, channels, offset, first, count, format == AV_SAMPLE_FMT_S64P);
    case AV_SAMPLE_FMT_FLT: case AV_SAMPLE_FMT_FLTP:
      return copyPCM<float>(destinations, channels, offset, first, count, format == AV_SAMPLE_FMT_FLTP);
    case AV_SAMPLE_FMT_DBL: case AV_SAMPLE_FMT_DBLP:
      return copyPCM<double>(destinations, channels, offset, first, count, format == AV_SAMPLE_FMT_DBLP);
    default: return false;
    }
  }
};
} // namespace

MediaSourceInfo inspectFFmpegMedia(const File& file)
{
  const FFmpegInput input(file);
  // A capa de um MP3 (ID3 APIC) aparece na FFmpeg como uma trilha de vídeo de
  // um quadro. Como no Mac (AVAsset não a conta), ela não torna o arquivo um
  // vídeo: senão um .mpeg de áudio com capa ia para Vídeos e tocava mudo com
  // "Sem áudio" ligado.
  bool video = false;
  for (unsigned i = 0; i < input.format->nb_streams && !video; ++i) {
    const auto* stream = input.format->streams[i];
    video = stream->codecpar->codec_type == AVMEDIA_TYPE_VIDEO &&
            !(stream->disposition & AV_DISPOSITION_ATTACHED_PIC);
  }
  return {input.duration(), input.bestStream(AVMEDIA_TYPE_AUDIO) >= 0, video};
}

std::unique_ptr<AudioFormatReader> openFFmpegAudio(const File& file, std::shared_ptr<const OggOpusSeekIndex> index)
{
  return std::make_unique<FFmpegAudioReader>(file, std::move(index));
}

std::unique_ptr<AudioFormatReader> openFFmpegAudio(const File& file)
{
  return openFFmpegAudio(file, {});
}

} // namespace catlive

#endif
