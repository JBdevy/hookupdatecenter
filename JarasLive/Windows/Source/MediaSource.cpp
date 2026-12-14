#include "MediaSource.h"
#include "OggOpusSeekIndex.h"
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <wrl/client.h>
namespace catlive {
namespace {
using Microsoft::WRL::ComPtr;
struct Apartment {
    HRESULT result=CoInitializeEx(nullptr,COINIT_MULTITHREADED);
    ~Apartment(){if(SUCCEEDED(result))CoUninitialize();}
};
void check(HRESULT result) {if(FAILED(result))throw std::runtime_error("Não foi possível ler esta mídia (Windows " + std::to_string((unsigned long)result) + ").");}
ComPtr<IMFSourceReader> openSource(const File &file) {
    static const HRESULT startup=MFStartup(MF_VERSION);
    check(startup);ComPtr<IMFSourceReader> reader;
    check(MFCreateSourceReaderFromURL(file.getFullPathName().toWideCharPointer(),nullptr,&reader));return reader;
}
double duration(IMFSourceReader *reader) {
    PROPVARIANT value;PropVariantInit(&value);
    check(reader->GetPresentationAttribute(MF_SOURCE_READER_MEDIASOURCE,MF_PD_DURATION,&value));
    double result=value.vt==VT_UI8?double(value.uhVal.QuadPart)/1e7:value.vt==VT_I8?double(value.hVal.QuadPart)/1e7:0;
    PropVariantClear(&value);return result;
}
bool hasStream(IMFSourceReader *reader,DWORD stream) {ComPtr<IMFMediaType> type;return SUCCEEDED(reader->GetNativeMediaType(stream,0,&type));}
// MF seeks to a preceding sample/keyframe. Timestamp alignment below discards
// the leading samples instead of moving a video's audio relative to the grid.
class MediaReader final : public AudioFormatReader {
    ComPtr<IMFSourceReader> reader;
    std::vector<float> block;
    int64 blockStart=0,next=-1;
    bool ended=false;
  public:
    explicit MediaReader(const File &file):AudioFormatReader(nullptr,"Windows media") {
        Apartment apartment;reader=openSource(file);
        check(reader->SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS,FALSE));
        check(reader->SetStreamSelection(MF_SOURCE_READER_FIRST_AUDIO_STREAM,TRUE));
        ComPtr<IMFMediaType> format;check(MFCreateMediaType(&format));
        check(format->SetGUID(MF_MT_MAJOR_TYPE,MFMediaType_Audio));check(format->SetGUID(MF_MT_SUBTYPE,MFAudioFormat_Float));
        check(reader->SetCurrentMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM,nullptr,format.Get()));
        format.Reset();check(reader->GetCurrentMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM,&format));
        UINT32 rate=0,channels=0;check(format->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND,&rate));check(format->GetUINT32(MF_MT_AUDIO_NUM_CHANNELS,&channels));
        if(!rate||!channels||channels>128)throw std::runtime_error("Formato de áudio da mídia inválido.");
        sampleRate=rate;numChannels=channels;bitsPerSample=32;usesFloatingPointData=true;
        lengthInSamples=(int64)std::llround(duration(reader.Get())*sampleRate);
    }
    bool readSamples(int *const *dest,int channels,int offset,int64 start,int count) override {
        Apartment apartment;
        for(int ch=0;ch<channels;++ch)if(dest[ch])FloatVectorOperations::clear(reinterpret_cast<float*>(dest[ch])+offset,count);
        try {
            if(start!=next){PROPVARIANT at;PropVariantInit(&at);at.vt=VT_I8;at.hVal.QuadPart=(LONGLONG)std::llround(start/sampleRate*1e7);check(reader->SetCurrentPosition(GUID_NULL,at));block.clear();ended=false;}
            int copied=0,emptySamples=0;
            while(copied<count) {
                const int64 position=start+copied,blockEnd=blockStart+(int64)(block.size()/numChannels);
                if(!block.empty() && position>=blockStart && position<blockEnd) {
                    const int n=(int)std::min<int64>(count-copied,blockEnd-position);
                    for(int ch=0;ch<std::min(channels,(int)numChannels);++ch)if(dest[ch]) {
                        auto *out=reinterpret_cast<float*>(dest[ch])+offset+copied;
                        for(int i=0;i<n;++i)out[i]=block[(size_t)(position-blockStart+i)*numChannels+(size_t)ch];
                    }
                    copied+=n;continue;
                }
                if(!block.empty() && position<blockStart) {copied+=(int)std::min<int64>(count-copied,blockStart-position);continue;}
                block.clear();if(ended)break;
                DWORD flags=0;LONGLONG stamp=0;ComPtr<IMFSample> sample;
                check(reader->ReadSample(MF_SOURCE_READER_FIRST_AUDIO_STREAM,0,nullptr,&flags,&stamp,&sample));
                ended=(flags&MF_SOURCE_READERF_ENDOFSTREAM)!=0;
                if(!sample){if(++emptySamples>1000)throw std::runtime_error("Mídia sem amostras de áudio.");continue;}
                emptySamples=0;ComPtr<IMFMediaBuffer> buffer;check(sample->ConvertToContiguousBuffer(&buffer));
                BYTE *bytes=nullptr;DWORD size=0;check(buffer->Lock(&bytes,nullptr,&size));
                block.resize(size/sizeof(float));std::memcpy(block.data(),bytes,block.size()*sizeof(float));buffer->Unlock();
                blockStart=(int64)std::llround(stamp*sampleRate/1e7);
            }
            next=start+count;return true;
        } catch(...) {next=-1;return false;}
    }
};
class MediaFormat final : public AudioFormat {
    struct Prepared {
        std::shared_ptr<const OggOpusSeekIndex> opus;
        std::unique_ptr<AudioFormatReader> reader;
        int64 size;
        Time modified;
    };
    CriticalSection preparedLock;
    std::map<String, Prepared> prepared;
    size_t reservedCount = 0;

    std::unique_ptr<AudioFormatReader> openContainer(const File& file) {
        std::shared_ptr<const OggOpusSeekIndex> index;
        const auto size = file.getSize();
        const auto modified = file.getLastModificationTime();
        {
            const ScopedLock lock(preparedLock);
            const auto it = prepared.find(file.getFullPathName());
            if (it != prepared.end() && it->second.size == size && it->second.modified == modified) {
                if (it->second.reader) {
                    --reservedCount;
                    return std::move(it->second.reader);
                }
                index = it->second.opus;
            }
        }
        return openFFmpegAudio(file, std::move(index));
    }

  public:
    std::optional<PreparedContainerInfo> prepare(const File& file, bool reserveAtCursor,
                                                const std::function<void()>& checkpoint) {
        Prepared entry{{}, {}, file.getSize(), file.getLastModificationTime()};
        // Como no Mac, .ogg/.oga com Opus (ex.: áudio do WhatsApp) também ganham o
        // índice de páginas; o inspect ignora Ogg Vorbis/FLAC sem custo.
        if (file.hasFileExtension("opus;ogg;oga")) entry.opus = OggOpusSeekIndex::inspect(file, checkpoint);
        {
            const ScopedLock lock(preparedLock);
            reserveAtCursor = reserveAtCursor && reservedCount < 48;
        }
        std::optional<PreparedContainerInfo> info;
        if (reserveAtCursor) {
            try {
                entry.reader = openFFmpegAudio(file, entry.opus);
                info = PreparedContainerInfo{entry.reader->sampleRate, entry.reader->lengthInSamples, entry.reader->numChannels};
            } catch (const std::exception&) {} // The normal media reader can still open other codecs.
        }
        if (entry.opus || entry.reader) {
            const ScopedLock lock(preparedLock);
            auto previous = prepared.find(file.getFullPathName());
            if (previous != prepared.end() && previous->second.reader) --reservedCount;
            if (entry.reader && reservedCount < 48) ++reservedCount;
            else entry.reader.reset();
            prepared.insert_or_assign(file.getFullPathName(), std::move(entry));
        }
        return info;
    }

    MediaFormat():AudioFormat("Windows media",StringArray::fromTokens((videoMediaWildcards() + ";" + audioMediaWildcards()).replace("*", ""), ";", {})){}
    Array<int> getPossibleSampleRates()override{return {};}
    Array<int> getPossibleBitDepths()override{return {32};}
    bool canDoStereo()override{return true;}bool canDoMono()override{return true;}bool isCompressed()override{return true;}
    AudioFormatReader *createReaderFor(InputStream *stream,bool deleteOnFailure)override {
        if (auto* file = dynamic_cast<FileInputStream*>(stream)) {
            try {
                const auto& source = file->getFile();
                std::unique_ptr<AudioFormatReader> reader;
                const bool preferIndexedAudio = source.hasFileExtension("m4a;m4b;m4r;opus");
                if (preferIndexedAudio) {
                    try { reader = openContainer(source); }
                    catch (const std::exception&) {}
                }
                if (!reader && !source.hasFileExtension("mpg;mpeg;mp1;mp2;mpa")) {
                    try { reader = std::make_unique<MediaReader>(source); }
                    catch (const std::exception&) {}
                }
                if ((!reader || reader->lengthInSamples <= 0) && !preferIndexedAudio)
                    reader = openFFmpegAudio(source);
                if (!reader || reader->lengthInSamples <= 0) throw std::runtime_error("Mídia sem áudio.");
                reader->input = stream;
                return reader.release();
            } catch (...) {}
        }
        if(deleteOnFailure)delete stream;return nullptr;
    }
    std::unique_ptr<AudioFormatWriter> createWriterFor(std::unique_ptr<OutputStream>&,const AudioFormatWriterOptions&)override{return {};}
};
}
std::optional<PreparedContainerInfo> prepareContainerAudio(AudioFormatManager& formats, const File& file,
                                                          bool reserveAtCursor, const std::function<void()>& checkpoint) {
    for (auto* format : formats)
        if (auto* media = dynamic_cast<MediaFormat*>(format)) return media->prepare(file, reserveAtCursor, checkpoint);
    return {};
}
MediaSourceInfo inspectMediaSource(const File &file) {
    if (file.hasFileExtension("mpg;mpeg")) return inspectFFmpegMedia(file);
    try {
        Apartment apartment;
        auto reader = openSource(file);
        MediaSourceInfo info{duration(reader.Get()), hasStream(reader.Get(), MF_SOURCE_READER_FIRST_AUDIO_STREAM),
                             hasStream(reader.Get(), MF_SOURCE_READER_FIRST_VIDEO_STREAM)};
        if ((info.audio || info.video) && info.duration > 0) return info;
    } catch (const std::exception&) {}
    return inspectFFmpegMedia(file);
}
Image decodeVideoFrame(const File &file, double seconds, double *actualSeconds) {
    Apartment apartment;
    static const HRESULT startup=MFStartup(MF_VERSION);check(startup);
    ComPtr<IMFAttributes> attributes;check(MFCreateAttributes(&attributes,1));
    check(attributes->SetUINT32(MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING,TRUE));
    ComPtr<IMFSourceReader> reader;
    check(MFCreateSourceReaderFromURL(file.getFullPathName().toWideCharPointer(),attributes.Get(),&reader));
    check(reader->SetStreamSelection(MF_SOURCE_READER_ALL_STREAMS,FALSE));
    check(reader->SetStreamSelection(MF_SOURCE_READER_FIRST_VIDEO_STREAM,TRUE));
    ComPtr<IMFMediaType> format;check(MFCreateMediaType(&format));
    check(format->SetGUID(MF_MT_MAJOR_TYPE,MFMediaType_Video));
    check(format->SetGUID(MF_MT_SUBTYPE,MFVideoFormat_RGB32));
    check(reader->SetCurrentMediaType(MF_SOURCE_READER_FIRST_VIDEO_STREAM,nullptr,format.Get()));
    format.Reset();check(reader->GetCurrentMediaType(MF_SOURCE_READER_FIRST_VIDEO_STREAM,&format));
    UINT32 width=0,height=0;check(MFGetAttributeSize(format.Get(),MF_MT_FRAME_SIZE,&width,&height));
    if(!width||!height||width>8192||height>8192)throw std::runtime_error("Invalid video size.");
    LONG stride=0;
    if(FAILED(MFGetStrideForBitmapInfoHeader(MFVideoFormat_RGB32.Data1,width,&stride)))
        stride=(LONG)(width*4);
    PROPVARIANT at;PropVariantInit(&at);at.vt=VT_I8;
    at.hVal.QuadPart=(LONGLONG)std::llround(std::max(0.,seconds)*1e7);
    check(reader->SetCurrentPosition(GUID_NULL,at));
    ComPtr<IMFSample> sample;LONGLONG timestamp=0;
    for(int attempt=0;attempt<100;++attempt) {
        DWORD flags=0;ComPtr<IMFSample> next;LONGLONG stamp=0;
        check(reader->ReadSample(MF_SOURCE_READER_FIRST_VIDEO_STREAM,0,nullptr,&flags,&stamp,&next));
        if(flags&static_cast<DWORD>(MF_SOURCE_READERF_ENDOFSTREAM))break;
        if(!next)continue;
        sample=std::move(next);timestamp=stamp;
        if(timestamp>=at.hVal.QuadPart)break;
    }
    if(!sample)return {};
    ComPtr<IMFMediaBuffer> buffer;check(sample->ConvertToContiguousBuffer(&buffer));
    BYTE *bytes=nullptr;DWORD size=0;check(buffer->Lock(&bytes,nullptr,&size));
    Image frame(Image::ARGB,(int)width,(int)height,true);
    const size_t rowBytes=(size_t)std::abs(stride);
    if(rowBytes>=(size_t)width*4&&rowBytes*height<=size) {
        Image::BitmapData pixels(frame,Image::BitmapData::writeOnly);
        for(UINT32 y=0;y<height;++y) {
            // Media Foundation's RGB32 buffer is bottom-up for a positive
            // stride; JUCE's bitmap rows are top-down.
            const BYTE *source=bytes+rowBytes*(stride<0?y:height-1-y);
            auto *dest=pixels.getLinePointer((int)y);
            for(UINT32 x=0;x<width;++x) {
                const auto *src=source+x*4;
                PixelARGB rgba;rgba.setARGB(255,src[2],src[1],src[0]);rgba.premultiply();
                *reinterpret_cast<PixelARGB*>(dest+x*pixels.pixelStride)=rgba;
            }
        }
    } else frame={};
    buffer->Unlock();
    if(actualSeconds)*actualSeconds=(double)timestamp/1e7;
    return frame;
}
void registerMediaSourceFormat(AudioFormatManager &formats){formats.registerFormat(new MediaFormat(),false);}
}
