#import "JarasVST3.h"
#if TARGET_OS_OSX
#import <CoreAudioKit/AUViewController.h>
#import <AudioToolbox/AudioToolbox.h>
#include "CatMIDISequenceBridge.h"
#include "JarasRealtimeClock.hpp"
#include "../../Core/Transport/PluginTransportClock.hpp"
#include "../../Core/Audio/VST3ParameterRestore.hpp"
#include "pluginterfaces/base/ipluginbase.h"
#include "pluginterfaces/base/ibstream.h"
#include "pluginterfaces/base/ustring.h"
#include "pluginterfaces/vst/ivstcomponent.h"
#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivsteditcontroller.h"
#include "pluginterfaces/vst/ivsthostapplication.h"
#include "pluginterfaces/vst/ivstmessage.h"
#include "pluginterfaces/vst/ivstattributes.h"
#include "pluginterfaces/vst/ivstparameterchanges.h"
#include "../../Core/Audio/VST3GainReduction.hpp"
#include "pluginterfaces/vst/ivstevents.h"
#include "pluginterfaces/vst/ivstprocesscontext.h"
#include "pluginterfaces/vst/vstspeaker.h"
#include "pluginterfaces/gui/iplugview.h"
#include "../../Core/ThirdParty/ARA/ARAVST3.h"
#include "../../Core/ThirdParty/ARA/ARAAudioUnit.h"
#include "../../Core/Include/VST2Interface.h"
#include <atomic>
#include <array>
#include <vector>
#include <memory>
#include <map>
#include <mutex>
#include <condition_variable>
#include <algorithm>
#include <cstring>
#include <cmath>
#include <stdexcept>
#include <cstdio>
using namespace Steinberg;
using namespace Steinberg::Vst;
namespace Steinberg {
DEF_CLASS_IID(IPlugView) DEF_CLASS_IID(IPlugFrame)
namespace Vst {
DEF_CLASS_IID(IComponent) DEF_CLASS_IID(IAudioProcessor) DEF_CLASS_IID(IEditController)
DEF_CLASS_IID(IHostApplication) DEF_CLASS_IID(IComponentHandler) DEF_CLASS_IID(IComponentHandler2) DEF_CLASS_IID(IConnectionPoint)
DEF_CLASS_IID(IMessage) DEF_CLASS_IID(IAttributeList) DEF_CLASS_IID(IParameterChanges) DEF_CLASS_IID(IParamValueQueue)
DEF_CLASS_IID(IEventList) DEF_CLASS_IID(IMidiMapping)
}}
namespace ARA {
DEF_CLASS_IID(IPlugInEntryPoint)
DEF_CLASS_IID(IPlugInEntryPoint2)
}
namespace {
template<class T> bool iidIs(const TUID id) { return FUnknownPrivate::iidEqual(id,T::iid); }
template<> bool iidIs<FUnknown>(const TUID id) { return FUnknownPrivate::iidEqual(id,FUnknown_iid); }
template<> bool iidIs<IBStream>(const TUID id) { return FUnknownPrivate::iidEqual(id,IBStream_iid); }
template<class T> T *query(FUnknown *object) { T *result=nullptr; if(object) object->queryInterface(T::iid,(void **)&result); return result; }
// The scanner enters before global FUID constructors run. Factory interface
// identifiers must therefore use their constant bytes in that early process.
template<> IPluginFactory2 *query<IPluginFactory2>(FUnknown *object) {
    IPluginFactory2 *result = nullptr;
    if (object) object->queryInterface(IPluginFactory2_iid, (void **)&result);
    return result;
}
template<> IPluginFactory3 *query<IPluginFactory3>(FUnknown *object) {
    IPluginFactory3 *result = nullptr;
    if (object) object->queryInterface(IPluginFactory3_iid, (void **)&result);
    return result;
}
#define FIXED_REF uint32 PLUGIN_API addRef() override { return 1; } uint32 PLUGIN_API release() override { return 1; }
NSString *text(const TChar *value) { return [NSString stringWithCharacters:(const unichar *)value length:std::char_traits<char16_t>::length((const char16_t *)value)]; }
class Attributes final: public IAttributeList {
    std::atomic<uint32> refs{1}; std::map<std::string,int64> ints; std::map<std::string,double> floats;
    std::map<std::string,std::u16string> strings; std::map<std::string,std::vector<uint8>> binaries;
public:
    tresult PLUGIN_API queryInterface(const TUID id,void **out) override { *out=nullptr; if(iidIs<FUnknown>(id)||iidIs<IAttributeList>(id)) { *out=this;addRef();return kResultOk; } return kNoInterface; }
    uint32 PLUGIN_API addRef() override { return ++refs; } uint32 PLUGIN_API release() override { auto n=--refs; if(!n) delete this; return n; }
    tresult PLUGIN_API setInt(AttrID id,int64 v) override { ints[id]=v;return kResultOk; }
    tresult PLUGIN_API getInt(AttrID id,int64 &v) override { auto i=ints.find(id);if(i==ints.end())return kResultFalse;v=i->second;return kResultOk; }
    tresult PLUGIN_API setFloat(AttrID id,double v) override { floats[id]=v;return kResultOk; }
    tresult PLUGIN_API getFloat(AttrID id,double &v) override { auto i=floats.find(id);if(i==floats.end())return kResultFalse;v=i->second;return kResultOk; }
    tresult PLUGIN_API setString(AttrID id,const TChar *v) override { strings[id]=(const char16_t *)v;return kResultOk; }
    tresult PLUGIN_API getString(AttrID id,TChar *v,uint32 bytes) override { auto i=strings.find(id);if(i==strings.end()||bytes<2)return kResultFalse; auto n=std::min<size_t>(bytes/2-1,i->second.size());memcpy(v,i->second.data(),n*2);v[n]=0;return kResultOk; }
    tresult PLUGIN_API setBinary(AttrID id,const void *v,uint32 n) override { binaries[id]=std::vector<uint8>((const uint8 *)v,(const uint8 *)v+n);return kResultOk; }
    tresult PLUGIN_API getBinary(AttrID id,const void *&v,uint32 &n) override { auto i=binaries.find(id);if(i==binaries.end())return kResultFalse;v=i->second.data();n=(uint32)i->second.size();return kResultOk; }
};
class Message final: public IMessage {
    std::atomic<uint32> refs{1}; std::string name; Attributes *attributes=new Attributes;
public:
    ~Message() { attributes->release(); }
    tresult PLUGIN_API queryInterface(const TUID id,void **out) override { *out=nullptr;if(iidIs<FUnknown>(id)||iidIs<IMessage>(id)){*out=this;addRef();return kResultOk;}return kNoInterface; }
    uint32 PLUGIN_API addRef() override { return ++refs; } uint32 PLUGIN_API release() override { auto n=--refs;if(!n)delete this;return n; }
    FIDString PLUGIN_API getMessageID() override { return name.c_str(); }
    void PLUGIN_API setMessageID(FIDString id) override { name=id?id:""; }
    IAttributeList *PLUGIN_API getAttributes() override { return attributes; }
};
class Host final: public IHostApplication {
public:
    FIXED_REF
    tresult PLUGIN_API queryInterface(const TUID id,void **out) override { *out=nullptr;if(iidIs<FUnknown>(id)||iidIs<IHostApplication>(id)){*out=this;return kResultOk;}return kNoInterface; }
    tresult PLUGIN_API getName(String128 name) override { UString(name,128).fromAscii("CatLive");return kResultOk; }
    tresult PLUGIN_API createInstance(TUID cid,TUID iid,void **out) override {
        *out=nullptr;
        if(iidIs<IMessage>(cid)&&iidIs<IMessage>(iid)) *out=new Message;
        else if(iidIs<IAttributeList>(cid)&&iidIs<IAttributeList>(iid)) *out=new Attributes;
        return *out?kResultOk:kNoInterface;
    }
};
class Stream final: public IBStream {
public:
    static constexpr int64 maximumSize=256*1024*1024;
    std::vector<uint8> bytes; int64 position=0; FIXED_REF
    Stream()=default;
    explicit Stream(NSData *data) {
        if(data.length>maximumSize)throw std::runtime_error("VST3 state exceeds the supported size.");
        if(data.length)bytes.assign((const uint8 *)data.bytes,(const uint8 *)data.bytes+data.length);
    }
    tresult PLUGIN_API queryInterface(const TUID id,void **out) override { *out=nullptr;if(iidIs<FUnknown>(id)||iidIs<IBStream>(id)){*out=this;return kResultOk;}return kNoInterface; }
    tresult PLUGIN_API read(void *data,int32 n,int32 *count) override {
        if(count)*count=0;
        if(n<0||(!data&&n)||position<0||position>maximumSize)return kInvalidArgument;
        const auto available=position<int64(bytes.size())?int64(bytes.size())-position:0;
        const auto size=std::min<int64>(n,available);
        if(size)memcpy(data,bytes.data()+position,size);
        position+=size;if(count)*count=int32(size);
        // Match the VST3 MemoryStream contract: a valid short/EOF read is
        // successful; the byte count communicates how much was available.
        return kResultOk;
    }
    tresult PLUGIN_API write(void *data,int32 n,int32 *count) override {
        if(count)*count=0;
        if(n<0||(!data&&n)||position<0||position>maximumSize||n>maximumSize-position)return kInvalidArgument;
        if(position+n>int64(bytes.size()))bytes.resize(position+n);
        if(n)memcpy(bytes.data()+position,data,n);
        position+=n;if(count)*count=n;return kResultOk;
    }
    tresult PLUGIN_API seek(int64 offset,int32 mode,int64 *result) override {
        int64 base=0;
        switch(mode){case kIBSeekSet:break;case kIBSeekCur:base=position;break;case kIBSeekEnd:base=int64(bytes.size());break;default:return kInvalidArgument;}
        // Check before addition: a malformed plugin state can request an
        // extreme relative offset, which must not overflow signed int64.
        if(base<0||base>maximumSize||offset < -base||offset>maximumSize-base)return kInvalidArgument;
        position=base+offset;if(result)*result=position;return kResultOk;
    }
    tresult PLUGIN_API tell(int64 *p) override { if(!p)return kInvalidArgument;*p=position;return kResultOk; }
    NSString *base64() { return [[NSData dataWithBytes:bytes.data() length:bytes.size()] base64EncodedStringWithOptions:0]; }
};
struct Module {
    CFBundleRef bundle=nullptr; IPluginFactory *factory=nullptr; bool entered=false;
    explicit Module(NSString *path) { try {
        bundle=CFBundleCreate(kCFAllocatorDefault,(__bridge CFURLRef)[NSURL fileURLWithPath:path]);
        if(!bundle||!CFBundleLoadExecutable(bundle))throw std::runtime_error("Could not load this VST3 module.");
        auto entry=(bool (*)(CFBundleRef))CFBundleGetFunctionPointerForName(bundle,CFSTR("bundleEntry"));
        if(entry){if(!entry(bundle))throw std::runtime_error("VST3 module initialization failed.");entered=true;}
        auto get=(IPluginFactory *(*)())CFBundleGetFunctionPointerForName(bundle,CFSTR("GetPluginFactory"));
        if(!get||!(factory=get()))throw std::runtime_error("This module does not provide a VST3 factory.");
        static Host applicationHost;
        if(auto f3=query<IPluginFactory3>(factory)){f3->setHostContext(&applicationHost);f3->release();}
    } catch (...) { close(); throw; } }
    ~Module(){close();}
    void close(){if(factory)factory->release();if(bundle){if(entered){auto exit=(bool (*)())CFBundleGetFunctionPointerForName(bundle,CFSTR("bundleExit"));if(exit)exit();}CFBundleUnloadExecutable(bundle);CFRelease(bundle);}}
};
struct ModuleSlot {
    std::weak_ptr<Module> owner;
    // Once a processor has entered the host, Cocoa objects and callbacks
    // created by the plugin can remain alive after the last instance dies.
    // Keep its initialized module through process exit, without retaining
    // the processor, controller, editor, or audio buffers.
    std::shared_ptr<Module> instantiated;
    std::atomic<bool> loaded{false};
};
struct ModuleRegistry {
    std::mutex mutex;
    std::condition_variable released;
    std::map<std::string,std::shared_ptr<ModuleSlot>> slots;
};
std::shared_ptr<Module> loadModule(NSString *path, bool forProcessing=false) {
    // The registry also belongs to each deleter, so process teardown cannot
    // destroy its mutex before the final editor/processor releases a bundle.
    static const auto registry=std::make_shared<ModuleRegistry>();
    NSString *canonical=path.stringByStandardizingPath.stringByResolvingSymlinksInPath;
    std::unique_lock<std::mutex> lock(registry->mutex);auto key=std::string(canonical.UTF8String);
    auto &entry=registry->slots[key];if(!entry)entry=std::make_shared<ModuleSlot>();
    const auto slot=entry;
    for(;;){
        if(auto existing=slot->owner.lock()){
            if(forProcessing)slot->instantiated=existing;
            return existing;
        }
        if(!slot->loaded)break;
        // A weak_ptr expires before its destructor finishes. A new instance
        // must wait for bundleExit/unload, otherwise that old unload can tear
        // down the executable and factory of the new processor.
        registry->released.wait(lock);
    }
    const auto lifetime=registry;
    auto loaded=std::shared_ptr<Module>(new Module(canonical),[lifetime,slot](Module *module){
        // shared_ptr invokes its deleter if allocating the control block
        // fails, before publication and while the caller still owns the lock.
        if(!slot->loaded.load()){delete module;return;}
        // Keep this slot occupied but allow other modules to load/unload
        // while plugin-owned teardown code runs.
        delete module;
        std::lock_guard<std::mutex> lock(lifetime->mutex);
        slot->owner.reset();
        slot->loaded=false;
        lifetime->released.notify_all();
    });
    slot->owner=loaded;slot->loaded=true;
    if(forProcessing)slot->instantiated=loaded;
    return loaded;
}
// Project paths belong to the machine that saved them. Resolve an unavailable
// path locally without changing the serialized preset or trusting a display name.
std::shared_ptr<Module> loadPluginModule(NSDictionary *spec) {
    NSString *path=spec[@"path"];
    auto files=NSFileManager.defaultManager;
    if([files fileExistsAtPath:path])return loadModule(path,true);
    FUID requested;
    if(!requested.fromString([spec[@"classID"] UTF8String]))return loadModule(path);
    NSMutableOrderedSet<NSString *> *candidates=[NSMutableOrderedSet orderedSet];
    auto defaults=NSUserDefaults.standardUserDefaults;
    NSData *catalogData=[defaults dataForKey:@"jaras.plugins.catalog"];
    id catalog=catalogData?[NSJSONSerialization JSONObjectWithData:catalogData options:0 error:nil]:nil;
    if([catalog isKindOfClass:NSArray.class])for(id entry in catalog) {
        if(![entry isKindOfClass:NSDictionary.class])continue;
        NSString *classID=entry[@"classID"],*candidate=entry[@"path"];
        if([classID isKindOfClass:NSString.class]&&[candidate isKindOfClass:NSString.class]&&
           [classID caseInsensitiveCompare:spec[@"classID"]]==NSOrderedSame)[candidates addObject:candidate];
    }
    NSString *basename=[[path stringByReplacingOccurrencesOfString:@"\\" withString:@"/"] lastPathComponent];
    NSMutableArray<NSString *> *roots=[NSMutableArray arrayWithArray:[defaults stringArrayForKey:@"jaras.plugins.paths"]?:@[]];
    [roots addObjectsFromArray:@[@"/Library/Audio/Plug-Ins/VST3",[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Audio/Plug-Ins/VST3"]]];
    for(NSString *root in roots) {
        NSString *expanded=root.stringByExpandingTildeInPath;
        [candidates addObject:[expanded.pathExtension.lowercaseString isEqualToString:@"vst3"]?expanded:[expanded stringByAppendingPathComponent:basename]];
    }
    for(NSString *candidate in candidates) {
        if(![files fileExistsAtPath:candidate])continue;
        try {
            auto module=loadModule(candidate);
            for(int32 index=0;index<module->factory->countClasses();++index) {
                PClassInfo info{};
                if(module->factory->getClassInfo(index,&info)==kResultOk && FUID(info.cid)==requested &&
                   strcmp(info.category,kVstAudioEffectClass)==0)return loadModule(candidate,true);
            }
        } catch(const std::exception &) { /* Try the other local installation. */ }
    }
    return loadModule(path); // Preserve the existing failure when no matching installation exists.
}
struct Param { ParamID id=0; std::atomic<double> pending{0}; std::atomic<bool> dirty{false}; };
class Queue final: public IParamValueQueue {
public:
    ParamID id=0; double value=0; FIXED_REF
    tresult PLUGIN_API queryInterface(const TUID uid,void **out) override {*out=nullptr;if(iidIs<FUnknown>(uid)||iidIs<IParamValueQueue>(uid)){*out=this;return kResultOk;}return kNoInterface;}
    ParamID PLUGIN_API getParameterId() override { return id; }
    int32 PLUGIN_API getPointCount() override {return 1;}
    tresult PLUGIN_API getPoint(int32 index,int32 &offset,ParamValue &v) override {if(index)return kInvalidArgument;offset=0;v=value;return kResultOk;}
    tresult PLUGIN_API addPoint(int32,ParamValue v,int32 &index) override {value=v;index=0;return kResultOk;}
};
class Changes final: public IParameterChanges {
public:
    std::unique_ptr<Queue[]> queues; int32 capacity=0,count=0; FIXED_REF
    // Host parameters have unique IDs and are visited once per block. Avoid
    // searching the preceding queues for every dirty parameter: large sampler
    // presets otherwise turn their first callback into quadratic work.
    void appendKnownParameter(ParamID id,ParamValue value) noexcept {
        if(count>=capacity)return;
        auto& queue=queues[count++];queue.id=id;queue.value=value;
    }
    tresult PLUGIN_API queryInterface(const TUID id,void **out) override {*out=nullptr;if(iidIs<FUnknown>(id)||iidIs<IParameterChanges>(id)){*out=this;return kResultOk;}return kNoInterface;}
    int32 PLUGIN_API getParameterCount() override {return count;}
    IParamValueQueue *PLUGIN_API getParameterData(int32 index) override {return index>=0&&index<count?&queues[index]:nullptr;}
    IParamValueQueue *PLUGIN_API addParameterData(const ParamID &id,int32 &index) override {for(int i=0;i<count;i++)if(queues[i].id==id){index=i;return &queues[i];}if(count==capacity)return nullptr;index=count++;queues[index].id=id;return &queues[index];}
};
class EventList final: public IEventList {
public:
    Event events[18432];int count=0;FIXED_REF
    tresult PLUGIN_API queryInterface(const TUID id,void **out) override {*out=nullptr;if(iidIs<FUnknown>(id)||iidIs<IEventList>(id)){*out=this;return kResultOk;}return kNoInterface;}
    int32 PLUGIN_API getEventCount() override{return count;}
    tresult PLUGIN_API getEvent(int32 index,Event &event) override{if(index<0||index>=count)return kInvalidArgument;event=events[index];return kResultOk;}
    tresult PLUGIN_API addEvent(Event &event) override{if(count==18432)return kResultFalse;events[count++]=event;return kResultOk;}
};
struct MIDI {uint8 status,data1,data2;};
struct MIDIPerformance {
    std::array<MIDI,1024> midi;
    std::atomic<unsigned> read{0},write{0};
    std::atomic<bool> panic{false};
    // Only the audio callback reads/writes held notes. Replacement instances
    // share the queue, then chase held notes in their first render block.
    uint8 held[16][128]{},sustained[16][128]{};
    bool pedal[16]{};std::atomic<bool> controllersChanged{false};
    std::atomic<double> controllers[16][130];
    MIDIPerformance(){for(auto &channel:controllers)for(auto &value:channel)value=-1;}
};
#include "JarasHostedAudioUnit.inc"
#include "JarasHostedVST2.inc"

// AUv2 units load synchronously in process. AUv3 units (app extensions such as
// Bronze Keys) require asynchronous, out-of-process instantiation: wait for it
// here, keeping the main run loop alive so the extension can finish launching.
static AVAudioUnit *instantiateHostedAudioUnit(AudioComponentDescription description, bool instrument) {
    const auto component = AudioComponentFindNext(nullptr, &description);
    if (!component) throw std::runtime_error("This Audio Unit is not installed.");
    AudioComponentDescription installed{};
    AudioComponentGetDescription(component, &installed);
    if (!(installed.componentFlags & kAudioComponentFlag_RequiresAsyncInstantiation)) {
        // Some AUv2 units (Melodyne) crash when constructed off the main thread, and
        // the offline export builds its graph on a background queue: construct them
        // on the main thread, as the live chain does, and wait here.
        auto make = [description, instrument]() -> AVAudioUnit * {
            return instrument ? [[AVAudioUnitMIDIInstrument alloc] initWithAudioComponentDescription:description]
                              : [[AVAudioUnitEffect alloc] initWithAudioComponentDescription:description];
        };
        if (NSThread.isMainThread) {
            @try { return make(); }
            @catch (NSException *error) { throw std::runtime_error(error.reason.UTF8String ?: "Audio Unit is unavailable."); }
        }
        struct Made { AVAudioUnit *unit = nil; NSString *message = nil; };
        auto made = std::make_shared<Made>();
        dispatch_semaphore_t built = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_main_queue(), ^{
            @try { made->unit = make(); }
            @catch (NSException *error) { made->message = error.reason; }
            dispatch_semaphore_signal(built);
        });
        if (dispatch_semaphore_wait(built, dispatch_time(DISPATCH_TIME_NOW, int64_t(20 * NSEC_PER_SEC))) != 0)
            throw std::runtime_error("The Audio Unit took too long to open.");
        if (!made->unit) throw std::runtime_error(made->message.UTF8String ?: "Audio Unit is unavailable.");
        return made->unit;
    }
    struct Result { AVAudioUnit *unit = nil; NSString *message = nil; std::atomic<bool> done{false}; };
    auto result = std::make_shared<Result>();
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    [AVAudioUnit instantiateWithComponentDescription:description
                                             options:kAudioComponentInstantiation_LoadOutOfProcess
                                   completionHandler:^(AVAudioUnit *unit, NSError *error) {
        result->unit = unit;
        result->message = error.localizedDescription;
        result->done.store(true, std::memory_order_release);
        dispatch_semaphore_signal(finished);
    }];
    constexpr double timeoutSeconds = 20;
    if (NSThread.isMainThread) {
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeoutSeconds];
        while (!result->done.load(std::memory_order_acquire) && deadline.timeIntervalSinceNow > 0)
            [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:.01]];
    } else {
        dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, int64_t(timeoutSeconds * NSEC_PER_SEC)));
    }
    if (!result->done.load(std::memory_order_acquire))
        throw std::runtime_error("The Audio Unit took too long to open.");
    if (!result->unit)
        throw std::runtime_error(result->message.UTF8String ?: "Audio Unit is unavailable.");
    return result->unit;
}
#include "JarasARAHost.inc"
class Instance final: public IComponentHandler, public IComponentHandler2 {
public:
    std::shared_ptr<Module> module; Host host; IComponent *component=nullptr; IAudioProcessor *processor=nullptr; IEditController *controller=nullptr;
    IConnectionPoint *source=nullptr,*destination=nullptr; bool initialized=false,controllerInitialized=false,active=false,processing=false;
    bool instrument=false;
    std::unique_ptr<HostedAudioUnit> audioUnit;
    std::unique_ptr<HostedVST2> vst2;
    std::unique_ptr<araHost::Document> ara;
    NSDictionary *araTimeline = nil;
    NSString *appliedARAState = nil;
    NSString *retainedARAState = nil;
    std::atomic<bool> araPlaybackAllowed{false};
    NSString *identifier, *classID; std::atomic<bool> bypass{false},hasChanges{false}; std::unique_ptr<Param[]> params; int paramCount=0; Changes changes;
    catlive::audio::VST3GainReduction reduction;
    std::vector<std::pair<ParamID,int>> parameterIndex;
    std::vector<AudioBusBuffers> inputs,outputs; std::vector<std::vector<float>> storage; std::vector<std::vector<float *>> pointers;
    EventList events;
    std::shared_ptr<MIDIPerformance> midiPerformance=std::make_shared<MIDIPerformance>();
    bool resumeMIDI=false;
    ParamID midiParameters[16][130];
    std::shared_ptr<std::atomic<bool>> editCallbacksActive=std::make_shared<std::atomic<bool>>(true);
    std::atomic<bool> hasNativeEditor{false};
    void (^edited)(void)=nil;
    void (^parameterEdited)(unsigned int,double,BOOL)=nil;
    double rate=48000; static constexpr int frames=4096; int mainIn=-1,mainOut=-1,auxIn=-1; int64 sampleTime=0; int processMode=kRealtime; NSString *appliedComponent=nil,*appliedController=nil;
    FIXED_REF
    tresult PLUGIN_API queryInterface(const TUID id,void **out) override {*out=nullptr;if(iidIs<FUnknown>(id)||iidIs<IComponentHandler>(id)){*out=static_cast<IComponentHandler*>(this);return kResultOk;}if(iidIs<IComponentHandler2>(id)){*out=static_cast<IComponentHandler2*>(this);return kResultOk;}return kNoInterface;}
    void notifyEdit(){if(edited){auto callback=edited;auto active=editCallbacksActive;dispatch_async(dispatch_get_main_queue(),^{if(active->load())callback();});}}
    tresult PLUGIN_API setDirty(TBool dirty) override{if(dirty)notifyEdit();return kResultOk;}
    tresult PLUGIN_API requestOpenEditor(FIDString) override{return kResultFalse;}
    tresult PLUGIN_API startGroupEdit() override{return kResultOk;}
    tresult PLUGIN_API finishGroupEdit() override{notifyEdit();return kResultOk;}
    tresult PLUGIN_API beginEdit(ParamID) override{return kResultOk;}
    void prepareParameterIndex() {
        parameterIndex.clear();parameterIndex.reserve(paramCount);
        for(int i=0;i<paramCount;++i)parameterIndex.emplace_back(params[i].id,i);
        std::sort(parameterIndex.begin(),parameterIndex.end());
    }
    tresult queueParameter(ParamID id,ParamValue value) {
        // The immutable index is prepared with the processor, not on audio.
        // Held-controller restoration also uses this path inside process().
        const auto found=std::lower_bound(parameterIndex.begin(),parameterIndex.end(),id,
            [](const auto& entry,ParamID key){return entry.first<key;});
        if(found==parameterIndex.end()||found->first!=id)return kInvalidArgument;
        auto& parameter=params[found->second];parameter.pending.store(value);
        parameter.dirty.store(true,std::memory_order_release);hasChanges.store(true,std::memory_order_release);
        return kResultOk;
    }
    tresult PLUGIN_API performEdit(ParamID id,ParamValue value) override {
        auto result=queueParameter(id,value);
        if(result==kResultOk&&parameterEdited){auto callback=parameterEdited;auto active=editCallbacksActive;dispatch_async(dispatch_get_main_queue(),^{if(active->load())callback(id,value,NO);});}
        return result;
    }
    tresult PLUGIN_API endEdit(ParamID id) override{
        if(parameterEdited&&controller){auto callback=parameterEdited;auto active=editCallbacksActive;auto value=controller->getParamNormalized(id);dispatch_async(dispatch_get_main_queue(),^{if(active->load())callback(id,value,YES);});}
        notifyEdit();return kResultOk;}
    tresult PLUGIN_API restartComponent(int32) override{return kResultFalse;}
    explicit Instance(NSDictionary *spec,double sampleRate,bool offline):rate(sampleRate),processMode(offline?kOffline:kRealtime) { try {
        identifier=spec[@"id"]; classID=spec[@"classID"];
        instrument=[spec[@"category"] containsString:@"Instrument"];
        araTimeline = spec[@"araTimeline"];
        retainedARAState = appliedARAState = spec[@"araState"];
        if ([spec[@"classID"] hasPrefix:vst2ClassPrefix]) {
            vst2 = std::make_unique<HostedVST2>(spec[@"path"], spec[@"classID"], rate, instrument, offline, spec[@"componentState"]);
            appliedComponent = spec[@"componentState"];
            bypass = [spec[@"bypassed"] boolValue];
            return;
        }
        if ([spec[@"classID"] hasPrefix:@"AU-"]) {
            const auto description = hostedAudioUnitDescription(spec[@"classID"]);
            AVAudioUnit *node = instantiateHostedAudioUnit(description, instrument);
            try {
                ara = araHost::bind(node.audioUnit, araTimeline, appliedARAState);
                if (!ara && [araTimeline[@"itemScoped"] boolValue])
                    throw std::runtime_error("This Audio Unit does not provide an ARA2 item editor.");
                audioUnit = std::make_unique<HostedAudioUnit>(node, rate, instrument, offline, spec[@"componentState"]);
            } catch (...) {
                // Like ~HostedAudioUnit: the unit is disposed on the main thread.
                if (!NSThread.isMainThread) {
                    AVAudioUnit *last = node;
                    node = nil;
                    dispatch_async(dispatch_get_main_queue(), ^{ (void)last; });
                }
                throw;
            }
            appliedComponent = spec[@"componentState"];
            bypass = [spec[@"bypassed"] boolValue];
            return;
        }
        module=loadPluginModule(spec);
        FUID uid;
        if(!uid.fromString([spec[@"classID"] UTF8String])||module->factory->createInstance(uid,IComponent::iid,(void **)&component)!=kResultOk||!component)throw std::runtime_error("Could not create this VST3 processor.");
        if(component->initialize(&host)!=kResultOk)throw std::runtime_error("VST3 processor initialization failed."); initialized=true;
        ara = araHost::bind(component, araTimeline, appliedARAState);
        if (!ara && [araTimeline[@"itemScoped"] boolValue])
            throw std::runtime_error("This VST3 does not provide an ARA2 item editor.");
        processor=query<IAudioProcessor>(component);if(!processor||processor->canProcessSampleSize(kSample32)!=kResultOk)throw std::runtime_error("This VST3 processor does not support 32-bit audio.");
        controller=query<IEditController>(component);
        if(!controller){TUID cid{};if(component->getControllerClassId(cid)==kResultOk&&module->factory->createInstance(cid,IEditController::iid,(void **)&controller)==kResultOk&&controller){if(controller->initialize(&host)!=kResultOk)throw std::runtime_error("VST3 controller initialization failed.");controllerInitialized=true;}}
        if(controller){controller->setComponentHandler(this);source=query<IConnectionPoint>(component);destination=query<IConnectionPoint>(controller);if(source&&destination){source->connect(destination);destination->connect(source);}}
        // Initialize the controller/processor link before restoring a saved
        // preset, matching the handshake used for a newly inserted instance.
        if(controller && [spec[@"componentState"] length]){
            Stream initial;
            if(component->getState(&initial)==kResultOk){initial.position=0;controller->setComponentState(&initial);}
        }
        auto restore=[&](NSString *key,auto target){NSData *data=[[NSData alloc] initWithBase64EncodedString:spec[key]?:@"" options:0];if(data.length){Stream stream(data);target(stream);}};
        restore(@"componentState",[&](Stream &stream){if(component->setState(&stream)!=kResultOk && [spec[@"strictImportState"] boolValue])throw std::runtime_error("VST3 rejected the imported processor state.");});
        if(controller){Stream stream;if(component->getState(&stream)==kResultOk){stream.position=0;controller->setComponentState(&stream);}restore(@"controllerState",[&](Stream &stream){if(controller->setState(&stream)!=kResultOk && [spec[@"strictImportState"] boolValue])throw std::runtime_error("VST3 rejected the imported controller state.");});}
        for(int bus=0;bus<component->getBusCount(kEvent,kInput);bus++)component->activateBus(kEvent,kInput,bus,bus==0);
        for(auto &channel:midiParameters)std::fill(std::begin(channel),std::end(channel),kNoParamId);
        std::unordered_set<ParamID> midiParameterIDs;
        if(auto mapping=query<IMidiMapping>(controller)){
            for(int channel=0;channel<16;channel++)for(int cc=0;cc<130;cc++){
                ParamID id=kNoParamId;
                if(mapping->getMidiControllerAssignment(0,channel,cc,id)==kResultOk && id!=kNoParamId){
                    midiParameters[channel][cc]=id;midiParameterIDs.insert(id);
                }
            }
            mapping->release();
        }
        int inCount=component->getBusCount(kAudio,kInput),outCount=component->getBusCount(kAudio,kOutput);
        if(inCount<0||inCount>64||outCount<1||outCount>64)throw std::runtime_error("Unsupported VST3 audio bus layout.");
        std::vector<SpeakerArrangement> in(inCount),out(outCount),nativeIn(inCount),nativeOut(outCount);
        for(int dir=0;dir<2;++dir){
            auto &arr=dir?out:in;
            for(int i=0;i<int(arr.size());++i){
                BusInfo info{};component->getBusInfo(kAudio,dir?kOutput:kInput,i,info);
                processor->getBusArrangement(dir?kOutput:kInput,i,arr[i]);
                (dir?nativeOut:nativeIn)[i]=arr[i];
                if(info.busType==kMain&&(dir?mainOut:mainIn)==-1){(dir?mainOut:mainIn)=i;arr[i]=SpeakerArr::kStereo;}
                else if(!dir&&info.busType==kAux&&auxIn==-1)auxIn=i; // first sidechain input
            }
        }
        if(mainOut<0)throw std::runtime_error("This VST3 processor has no main audio output.");
        if(processor->setBusArrangements(in.data(),inCount,out.data(),outCount)!=kResultOk){
            const auto supported=[](SpeakerArrangement bus){const auto channels=SpeakerArr::getChannelCount(bus);return channels==1||channels==2;};
            if(!supported(nativeOut[mainOut])||(mainIn>=0&&!supported(nativeIn[mainIn]))||
               processor->setBusArrangements(nativeIn.data(),inCount,nativeOut.data(),outCount)!=kResultOk)
                throw std::runtime_error("This VST3 processor requires an unsupported channel layout (CatLive supports mono and stereo).");
        }
        inputs.resize(inCount);outputs.resize(outCount);
        storage.reserve((inCount+outCount)*2);pointers.resize(inCount+outCount);
        for(int dir=0;dir<2;dir++){auto &buses=dir?outputs:inputs;for(int i=0;i<(int)buses.size();i++){BusInfo info{};component->getBusInfo(kAudio,dir?kOutput:kInput,i,info);if(info.channelCount<0||info.channelCount>64||(dir&&i==mainOut&&info.channelCount<1))throw std::runtime_error("Unsupported VST3 bus width.");auto &p=pointers[(dir?inCount:0)+i];p.resize(info.channelCount);for(int c=0;c<info.channelCount;c++){storage.emplace_back(frames,0);p[c]=storage.back().data();}buses[i].numChannels=info.channelCount;buses[i].channelBuffers32=p.data();component->activateBus(kAudio,dir?kOutput:kInput,i,i==(dir?mainOut:mainIn)||(!dir&&i==auxIn));}}
        if(controller){
            paramCount=std::min(65536,std::max(0,controller->getParameterCount()));
            params=std::make_unique<Param[]>(paramCount);changes.capacity=paramCount;changes.queues=std::make_unique<Queue[]>(paramCount);
            for(int i=0;i<paramCount;i++){
                ParameterInfo info{};controller->getParameterInfo(i,info);params[i].id=info.id;
                params[i].pending=controller->getParamNormalized(info.id);
                if(jaras::restoreControllerParameter(info,[spec[@"controllerState"] length]>0,midiParameterIDs)){
                    params[i].dirty=true;hasChanges=true;
                }
            }
            prepareParameterIndex();
            if (!instrument) reduction.configure(controller);
        }
        ProcessSetup setup{processMode,kSample32,frames,rate};if(processor->setupProcessing(setup)!=kResultOk)throw std::runtime_error("VST3 audio setup failed.");
        if(component->setActive(true)!=kResultOk)throw std::runtime_error("Could not activate this VST3 processor.");active=true;
        const auto processingResult=processor->setProcessing(true);
        if(processingResult!=kResultOk&&processingResult!=kNotImplemented)
            throw std::runtime_error("Could not start this VST3 processor ("+std::to_string(processingResult)+").");
        processing=true;
        appliedComponent=spec[@"componentState"];appliedController=spec[@"controllerState"];
        bypass=[spec[@"bypassed"] boolValue];
    } catch (...) { close(); throw; } }
    ~Instance(){close();}
    void close(){editCallbacksActive->store(false);audioUnit.reset();vst2.reset();if(processing)processor->setProcessing(false);if(active)component->setActive(false);if(source&&destination){source->disconnect(destination);destination->disconnect(source);}if(source)source->release();if(destination)destination->release();if(controller){controller->setComponentHandler(nullptr);if(controllerInitialized)controller->terminate();controller->release();}if(processor)processor->release();if(component){if(initialized)component->terminate();component->release();}ara.reset();}
    void enqueue(uint8 status,uint8 data1,uint8 data2){
        auto &midi=midiPerformance->midi;auto &midiRead=midiPerformance->read;auto &midiWrite=midiPerformance->write;auto &panic=midiPerformance->panic;
        int kind=status&0xf0,channel=status&15;
        const bool rawMIDI=audioUnit||vst2;
        if(!rawMIDI && (kind==0xb0||kind==0xe0)){auto cc=kind==0xe0?129:data1;if(cc<130){const double value=kind==0xe0?double(data1|(data2<<7))/16383.:double(data2)/127.;midiPerformance->controllers[channel][cc]=value;midiPerformance->controllersChanged=true;if(midiParameters[channel][cc]!=kNoParamId)queueParameter(midiParameters[channel][cc],value);}if(kind==0xb0&&data1>=120)panic=true;return;}
        if(!rawMIDI && kind!=0x80&&kind!=0x90)return;
        auto write=midiWrite.load(std::memory_order_relaxed),read=midiRead.load(std::memory_order_acquire);
        if(write-read>=midi.size()){panic=true;return;}
        midi[write%midi.size()]={status,data1,data2};midiWrite.store(write+1,std::memory_order_release);
    }
    void process(AudioBufferList *buffer,unsigned count,const jaras::PluginTransport& transport,const CatMIDIEvent* sequence,unsigned sequenceCount,const float *const *sidechain=nullptr){
        if(bypass.load()||count>frames)return;
        if (ara && (!ara->coversTrack || !araPlaybackAllowed.load(std::memory_order_relaxed))) return;
        auto &midi=midiPerformance->midi;auto &midiRead=midiPerformance->read;auto &midiWrite=midiPerformance->write;auto &panic=midiPerformance->panic;auto &held=midiPerformance->held;
        if (audioUnit || vst2) {
            // Audio Units and VST2 take raw MIDI bytes with a sample offset.
            auto deliver = [&](auto &target) {
                if (panic.exchange(false)) {
                    for (uint8 channel = 0; channel < 16; ++channel) {
                        target.send(0, {uint8(0xb0 | channel), 64, 0});
                        target.send(0, {uint8(0xb0 | channel), 123, 0});
                    }
                    midiRead.store(midiWrite.load(std::memory_order_acquire), std::memory_order_release);
                }
                auto read = midiRead.load(std::memory_order_relaxed);
                const auto write = midiWrite.load(std::memory_order_acquire);
                while (read != write) target.send(0, midi[read++ % midi.size()]);
                midiRead.store(read, std::memory_order_release);
                for (unsigned index = 0; index < sequenceCount; ++index) {
                    const auto &event = sequence[index];
                    target.send(event.offset, {event.status, event.pitch, event.velocity});
                }
                target.process(buffer, count, transport, ara != nullptr, sidechain);
            };
            if (audioUnit) deliver(*audioUnit); else deliver(*vst2);
            return;
        }
        const bool resuming=resumeMIDI;
        if(midiPerformance->controllersChanged.exchange(false)||resuming){
            for(int channel=0;channel<16;++channel){
                const bool pedal=midiPerformance->controllers[channel][64].load()>=.5;
                if(!pedal)memset(midiPerformance->sustained[channel],0,sizeof(midiPerformance->sustained[channel]));
                midiPerformance->pedal[channel]=pedal;
            }
        }
        uint8 resumed[16][128],resumedReleased[16][128];
        if(resuming){
            memcpy(resumed,held,sizeof(resumed));memcpy(resumedReleased,midiPerformance->sustained,sizeof(resumedReleased));resumeMIDI=false;
            for(int channel=0;channel<16;++channel)for(int cc=0;cc<130;++cc){
                const auto value=midiPerformance->controllers[channel][cc].load();
                if(value>=0&&midiParameters[channel][cc]!=kNoParamId)queueParameter(midiParameters[channel][cc],value);
            }
        }
        // Report exact silence to the plugin, including unused sidechain buses.
        // Still process every block: MIDI instruments and effect tails may
        // produce audio with silent input. Storage was allocated during setup.
        for(unsigned index=0;index<inputs.size();++index) {
            auto &input=inputs[index]; input.silenceFlags=0;
            for(int c=0;c<input.numChannels;++c) {
                auto destination=input.channelBuffers32[c];
                const float *source=(!ara && int(index)==mainIn && c<2 && c<int(buffer->mNumberBuffers))
                    ? static_cast<const float*>(buffer->mBuffers[c].mData) : nullptr;
                bool silent=true;
                if(int(index)==auxIn && sidechain && c<2) {
                    // Sends routed to 3+4 of this track reach the sidechain.
                    if(input.numChannels==1)for(unsigned frame=0;frame<count;++frame)destination[frame]=.5f*(sidechain[0][frame]+sidechain[1][frame]);
                    else memcpy(destination,sidechain[c],count*sizeof(float));
                    for(unsigned frame=0;frame<count;++frame) if(destination[frame]!=0) { silent=false; break; }
                } else if(source) {
                    if(input.numChannels==1 && buffer->mNumberBuffers>1 && buffer->mBuffers[1].mData){
                        const auto right=static_cast<const float*>(buffer->mBuffers[1].mData);
                        for(unsigned frame=0;frame<count;++frame)destination[frame]=.5f*(source[frame]+right[frame]);
                    } else memcpy(destination,source,count*sizeof(float));
                    for(unsigned frame=0;frame<count;++frame) if(destination[frame]!=0) { silent=false; break; }
                } else memset(destination,0,count*sizeof(float));
                if(silent) input.silenceFlags |= uint64(1)<<c;
            }
        }
        for(auto &bus:outputs){bus.silenceFlags=0;for(int c=0;c<bus.numChannels;c++)memset(bus.channelBuffers32[c],0,count*sizeof(float));}
        changes.count=0;
        if(hasChanges.exchange(false,std::memory_order_acq_rel))
            for(int i=0;i<paramCount;i++)
                if(params[i].dirty.exchange(false,std::memory_order_acq_rel))
                    changes.appendKnownParameter(params[i].id,params[i].pending.load());
        events.count=0;
        auto recordNote=[&](int channel,int note,uint8 velocity){
            if(velocity){held[channel][note]=velocity;midiPerformance->sustained[channel][note]=0;}
            else{if(midiPerformance->pedal[channel]&&held[channel][note])midiPerformance->sustained[channel][note]=held[channel][note];held[channel][note]=0;}
        };
        if(panic.load()){memset(midiPerformance->sustained,0,sizeof(midiPerformance->sustained));if(resuming){memset(resumed,0,sizeof(resumed));memset(resumedReleased,0,sizeof(resumedReleased));}bool remaining=false;for(int channel=0;channel<16;channel++)for(int note=0;note<128;note++)if(held[channel][note]){Event event{};event.type=Event::kNoteOffEvent;event.noteOff.channel=channel;event.noteOff.pitch=note;event.noteOff.noteId=-1;if(events.addEvent(event)==kResultOk)held[channel][note]=false;else remaining=true;}panic=remaining;}
        auto read=midiRead.load(std::memory_order_relaxed),write=midiWrite.load(std::memory_order_acquire);
        while(read!=write&&events.count<18432){auto message=midi[read++%midi.size()];Event event{};int channel=message.status&15,note=message.data1&127;bool on=(message.status&0xf0)==0x90&&message.data2>0;event.type=on?Event::kNoteOnEvent:Event::kNoteOffEvent;if(on){event.noteOn.channel=channel;event.noteOn.pitch=note;event.noteOn.velocity=message.data2/127.f;event.noteOn.noteId=-1;}else{event.noteOff.channel=channel;event.noteOff.pitch=note;event.noteOff.velocity=message.data2/127.f;event.noteOff.noteId=-1;}events.addEvent(event);recordNote(channel,note,on?message.data2:0);}
        midiRead.store(read,std::memory_order_release);
        for(unsigned i=0;i<sequenceCount;++i) {
            const auto& message=sequence[i];Event event{};event.sampleOffset=message.offset;
            const int channel=message.status&15,note=message.pitch;
            const bool on=(message.status&0xf0)==0x90;
            event.type=on?Event::kNoteOnEvent:Event::kNoteOffEvent;
            if(on){event.noteOn.channel=channel;event.noteOn.pitch=note;event.noteOn.velocity=message.velocity/127.f;event.noteOn.noteId=-1;}
            else{event.noteOff.channel=channel;event.noteOff.pitch=note;event.noteOff.noteId=-1;}
            events.addEvent(event);recordNote(channel,note,on?message.velocity:0);
        }
        if(resuming)for(int channel=0;channel<16;++channel)for(int note=0;note<128;++note){
            const auto velocity=resumed[channel][note]?resumed[channel][note]:resumedReleased[channel][note];
            if(!velocity)continue;
            Event event{};event.flags=Event::kUserReserved1;event.type=Event::kNoteOnEvent;event.noteOn.channel=channel;event.noteOn.pitch=note;
            event.noteOn.velocity=velocity/127.f;event.noteOn.noteId=-1;events.addEvent(event);
            if(!resumed[channel][note]){event={};event.type=Event::kNoteOffEvent;event.noteOff.channel=channel;event.noteOff.pitch=note;event.noteOff.noteId=-1;events.addEvent(event);}
        }
        std::sort(events.events,events.events+events.count,[](const Event&a,const Event&b){
            if(a.sampleOffset!=b.sampleOffset)return a.sampleOffset<b.sampleOffset;
            // Chasing happens before ordinary offset-zero note-offs. This also
            // rebuilds pedal-held voices with NoteOn then NoteOff at the same
            // sample, so releasing the pedal subsequently releases the voice.
            const bool resumeA=a.flags&Event::kUserReserved1,resumeB=b.flags&Event::kUserReserved1;
            if(resumeA!=resumeB)return resumeA;
            return a.type==Event::kNoteOffEvent&&b.type==Event::kNoteOnEvent;
        });
        if(resuming)for(int index=0;index<events.count;++index)events.events[index].flags&=~Event::kUserReserved1;
        ProcessContext context{};context.sampleRate=rate;context.projectTimeSamples=llround(transport.seconds*rate);
        context.tempo=transport.tempo;context.timeSigNumerator=transport.numerator;context.timeSigDenominator=transport.denominator;
        context.projectTimeMusic=transport.quarterNotes;context.barPositionMusic=transport.barStartQuarterNotes;
        context.state=ProcessContext::kBarPositionValid|ProcessContext::kTempoValid|ProcessContext::kTimeSigValid|ProcessContext::kProjectTimeMusicValid|(transport.playing?ProcessContext::kPlaying:0);
        ProcessData data;data.processMode=processMode;data.numSamples=count;data.numInputs=(int)inputs.size();data.numOutputs=(int)outputs.size();data.inputs=inputs.data();data.outputs=outputs.data();data.inputParameterChanges=&changes;data.inputEvents=&events;data.processContext=&context;
        if (reduction.supported()) { reduction.begin(); data.outputParameterChanges = &reduction; }
        if(processor->process(data)==kResultOk){reduction.end();auto &bus=outputs[mainOut];for(int c=0;c<(int)std::min(2u,buffer->mNumberBuffers);c++)if(buffer->mBuffers[c].mData){auto dest=(float *)buffer->mBuffers[c].mData;auto source=bus.channelBuffers32[std::min(c,bus.numChannels-1)];if(bus.silenceFlags&(1ull<<std::min(c,bus.numChannels-1))){if(!instrument)memset(dest,0,count*sizeof(float));}else for(unsigned f=0;f<count;f++){const float generated=std::isfinite(source[f])?source[f]:0;dest[f]=(instrument?dest[f]:0)+generated;}}}
        sampleTime+=count;
    }
    NSDictionary *replacementSpec(NSDictionary *spec){
        NSString *c=spec[@"componentState"],*v=spec[@"controllerState"];
        NSString *archive = spec[@"araState"];
        if (archive != appliedARAState && ![archive isEqualToString:appliedARAState]) return spec;
        if((c==appliedComponent||[c isEqualToString:appliedComponent])&&(v==appliedController||[v isEqualToString:appliedController]))return nil;
        auto current=state();
        if((!c||[c isEqualToString:current[@"componentState"]])&&(!v||[v isEqualToString:current[@"controllerState"]])){
            // A save may acknowledge the current preset without changing DSP.
            appliedComponent=c;appliedController=v;return nil;
        }
        NSMutableDictionary *replacement=[spec mutableCopy];
        // Missing blobs mean "leave this portion unchanged", as before.
        if(!c)replacement[@"componentState"]=current[@"componentState"];
        if(!v)replacement[@"controllerState"]=current[@"controllerState"];
        return replacement;
    }
    NSDictionary *state(){
        NSMutableDictionary *state;
        if (audioUnit || vst2) {
            state = [(audioUnit ? audioUnit->state() : vst2->state()) mutableCopy];
            if (!state) return nil;
        } else {
            Stream componentData,controllerData;
            if(component->getState(&componentData)!=kResultOk)return nil;
            if(controller)controller->getState(&controllerData);
            state = [@{@"componentState":componentData.base64(),@"controllerState":controllerData.base64()} mutableCopy];
        }
        if (ara) {
            auto archive = ara->state();
            if (!archive) return nil;
            if (archive.length) state[@"araState"] = archive;
        } else if (retainedARAState.length) state[@"araState"] = retainedARAState;
        return state;
    }
};
struct Chain {std::vector<std::shared_ptr<Instance>> instances;};
struct Kernel {
    CatMIDISequence sequence;
    std::atomic<bool> instrumentMIDIInput{false};
    jaras::PluginTransportClock transportClock;
    std::atomic<double> sampleRate{48000};
    std::atomic<jaras::PluginTempoMap*> publishedTempo{nullptr};
    std::unique_ptr<jaras::PluginTempoMap> tempoMap;
    std::vector<std::unique_ptr<jaras::PluginTempoMap>> retiredTempos;
    std::atomic<Chain *> published{nullptr}; std::atomic<unsigned> readers{0}; std::unique_ptr<Chain> current;std::vector<std::unique_ptr<Chain>> retired;
    // The sidechain input of the node (its second bus), when connected.
    std::array<std::array<float,4096>,2> sidechain{};
    void process(AudioBufferList *b,unsigned n,const AudioTimeStamp* timestamp,bool hasSidechain=false){
        jaras::ScopedAudioDenormals denormals;
        const float *side[2]={sidechain[0].data(),sidechain[1].data()};
        catRenderMIDISequence(sequence,timestamp,sampleRate.load(),n);
        if(!published.load())return;
        readers.fetch_add(1);auto chain=published.load();
        const auto transport=transportClock.render(catMIDIClock(timestamp,sampleRate.load()),sampleRate.load(),n,publishedTempo.load());
        if(chain)for(auto &i:chain->instances)i->process(b,n,transport,sequence.events.data(),sequence.count,hasSidechain&&n<=4096?side:nullptr);
        readers.fetch_sub(1);
    }
    double latency(){
        // CoreAudio can query latency concurrently with insert removal. Use
        // the render reader lease, and keep querying the processor so a
        // parameter-dependent latency is never frozen at initial setup.
        readers.fetch_add(1);auto chain=published.load();double seconds=0;
        if(chain)for(auto &i:chain->instances)if(!i->bypass.load())seconds+=i->vst2 ? i->vst2->latencySeconds() : i->audioUnit ? i->audioUnit->unit.latency : i->processor->getLatencySamples()/i->rate;
        readers.fetch_sub(1);return seconds;
    }
    double tail(){
        // Plugins report their own tail. Infinite tails are clamped by the
        // caller, which also keeps a minimum for plugins that report zero.
        readers.fetch_add(1);auto chain=published.load();double seconds=0;
        if(chain)for(auto &i:chain->instances)if(!i->bypass.load()){
            double t=0;
            if(i->vst2)t=i->vst2->tailSeconds();
            else if(i->audioUnit)t=i->audioUnit->unit.tailTime;
            else{const uint32 samples=i->processor->getTailSamples();t=samples==kInfiniteTail?HUGE_VAL:samples/i->rate;}
            seconds+=std::isfinite(t)&&t>0?t:(t>0?3600:0);
        }
        readers.fetch_sub(1);return seconds;
    }
    void replace(std::unique_ptr<Chain> next){
        // Reserve ownership before publication. If allocation fails, keep the
        // live chain intact instead of freeing an in-flight reader's old one.
        if(current)retired.emplace_back();
        if(current)retired.back()=std::move(current);
        current=std::move(next);published.store(current.get());
        if(readers.load()==0)retired.clear();
    }
    std::shared_ptr<Instance> find(NSString *id){if(current)for(auto &i:current->instances)if([i->identifier isEqualToString:id])return i;return nullptr;}
};
class Frame final: public IPlugFrame {
    __weak NSView *owner;
    bool resizing = false;
public:
    explicit Frame(NSView *view):owner(view){}
    FIXED_REF
    tresult PLUGIN_API queryInterface(const TUID id,void **out) override{*out=nullptr;if(iidIs<FUnknown>(id)||iidIs<IPlugFrame>(id)){*out=this;return kResultOk;}return kNoInterface;}
    tresult PLUGIN_API resizeView(IPlugView *view,ViewRect *rect) override{
        if(!rect||!owner||![NSThread isMainThread]||resizing||rect->getWidth()<=0||rect->getHeight()<=0)return kResultFalse;
        resizing = true;
        NSSize extra = NSZeroSize;
        if(owner.window) {
            extra.width = std::max(0.0, owner.window.contentView.bounds.size.width-owner.frame.size.width);
            extra.height = std::max(0.0, owner.window.contentView.bounds.size.height-owner.frame.size.height);
        }
        [owner setFrameSize:NSMakeSize(rect->getWidth(),rect->getHeight())];
        if([owner.identifier isEqualToString:@"catlive.managedPluginEditor"])
            [[NSNotificationCenter defaultCenter] postNotificationName:@"CatLivePluginEditorSizeChanged" object:owner];
        else
            [owner.window setContentSize:NSMakeSize(rect->getWidth()+extra.width,rect->getHeight()+extra.height)];
        resizing = false;
        return kResultOk;
    }
};
NSError *failure(const std::exception &e){return [NSError errorWithDomain:@"JarasVST3" code:1 userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithUTF8String:e.what()]}];}
}
@interface JarasVSTAudioUnit: AUAudioUnit {
@public Kernel kernel; AUAudioUnitBus *_input,*_sidechain,*_output;AUAudioUnitBusArray *_inputs,*_outputs;
}
@end
@implementation JarasVSTAudioUnit
- (instancetype)initWithComponentDescription:(AudioComponentDescription)d options:(AudioComponentInstantiationOptions)o error:(NSError **)e {if((self=[super initWithComponentDescription:d options:o error:e])){auto f=[[AVAudioFormat alloc]initStandardFormatWithSampleRate:48000 channels:2];_input=[[AUAudioUnitBus alloc]initWithFormat:f error:e];_sidechain=[[AUAudioUnitBus alloc]initWithFormat:f error:e];_output=[[AUAudioUnitBus alloc]initWithFormat:f error:e];_inputs=[[AUAudioUnitBusArray alloc]initWithAudioUnit:self busType:AUAudioUnitBusTypeInput busses:@[_input,_sidechain]];_outputs=[[AUAudioUnitBusArray alloc]initWithAudioUnit:self busType:AUAudioUnitBusTypeOutput busses:@[_output]];self.maximumFramesToRender=4096;}return self;}
- (AUAudioUnitBusArray *)inputBusses{return _inputs;}
- (AUAudioUnitBusArray *)outputBusses{return _outputs;}
- (NSTimeInterval)latency {return kernel.latency();}
- (NSTimeInterval)tailTime {return kernel.tail();}
- (AUInternalRenderBlock)internalRenderBlock {Kernel *state=&kernel;return ^AUAudioUnitStatus(AudioUnitRenderActionFlags *flags,const AudioTimeStamp *t,AVAudioFrameCount n,NSInteger bus,AudioBufferList *out,const AURenderEvent *events,AURenderPullInputBlock pull){if(!pull)return kAudioUnitErr_NoConnection;auto result=pull(flags,t,n,0,out);
    // Bus 1 is the sidechain (3+4). It is pulled only when connected.
    bool side=false;
    if(result==noErr&&n<=4096){
        struct{UInt32 count;AudioBuffer buffers[2];}list{2,{{1,UInt32(n*sizeof(float)),state->sidechain[0].data()},{1,UInt32(n*sizeof(float)),state->sidechain[1].data()}}};
        AudioUnitRenderActionFlags sideFlags=0;
        if(pull(&sideFlags,t,n,1,reinterpret_cast<AudioBufferList*>(&list))==noErr){
            side=true;
            for(int c=0;c<2;c++){auto data=static_cast<const float*>(list.buffers[c].mData);if(!data)data=static_cast<const float*>(list.buffers[0].mData);
                if(data&&data!=state->sidechain[c].data())memcpy(state->sidechain[c].data(),data,n*sizeof(float));
                else if(!data)memset(state->sidechain[c].data(),0,n*sizeof(float));}
        }
    }
    if(result==noErr)state->process(out,n,t,side);if(state->published.load())*flags&=~kAudioUnitRenderAction_OutputIsSilence;return result;};}
@end
@interface JarasVSTEditorView: NSView {
@public
    std::shared_ptr<Instance> instance;
    IPlugView *plugView;
    std::unique_ptr<Frame> frame;
    BOOL attached;
@private
    NSTimer *araUpdates;
}
- (void)replaceInstance:(std::shared_ptr<Instance>)replacement;
@end
static NSHashTable<JarasVSTEditorView *> *nativeEditors(){
    // Only the main thread accesses Cocoa editors, including this weak table.
    static NSHashTable<JarasVSTEditorView *> *views;
    if(!views)views=[NSHashTable weakObjectsHashTable];
    return views;
}
@implementation JarasVSTEditorView
- (void)replaceInstance:(std::shared_ptr<Instance>)replacement {
    [araUpdates invalidate]; araUpdates = nil;
    auto next=replacement->controller?replacement->controller->createView(ViewType::kEditor):nullptr;
    if(next&&next->isPlatformTypeSupported(kPlatformTypeNSView)!=kResultOk){next->release();next=nullptr;}
    // Remove the old editor while its controller is still retained. The NSView
    // stays in its existing FX window, and edits now address the new processor.
    if(plugView){if(attached)plugView->removed();plugView->setFrame(nullptr);plugView->release();}
    attached=NO;plugView=next;instance=std::move(replacement);
    if(plugView){plugView->setFrame(frame.get());[self attachEditor];}
    self.needsDisplay=YES;
}
- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if(!plugView) return;
    if(!self.window) {
        [araUpdates invalidate]; araUpdates = nil;
        const BOOL wasAttached=attached; attached=NO; if(wasAttached) plugView->removed(); return;
    }
    if(attached) return;
    // Attach after the panel is ordered on screen; GPU-backed Cocoa editors
    // cannot initialize their surface while the parent window is still hidden.
    dispatch_async(dispatch_get_main_queue(), ^{ [self attachEditor]; });
}
- (void)attachEditor {
    if(!plugView || attached || !self.window || !self.window.visible) return;
    if (instance->ara) instance->ara->selectTrack();
    attached=YES; // Resize callbacks issued by attached() must reach onSize().
    attached=plugView->attached((__bridge void *)self,kPlatformTypeNSView)==kResultOk;
    if(!attached) return;
    if (instance->ara) {
        __weak JarasVSTEditorView *weakView = self;
        araUpdates = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *) {
            JarasVSTEditorView *view = weakView;
            if (!view) return;
            auto current = view->instance;
            if (current->ara && current->ara->poll() && current->edited) current->edited();
        }];
    }
    ViewRect rect;
    if(plugView->getSize(&rect)==kResultOk && rect.getWidth()>0 && rect.getHeight()>0) frame->resizeView(plugView,&rect);
    self.needsDisplay=YES;
}
- (BOOL)isFlipped{return YES;}
- (void)setFrameSize:(NSSize)size {
    ViewRect rect(0,0,(int32)size.width,(int32)size.height);
    if(plugView)plugView->checkSizeConstraint(&rect);
    [super setFrameSize:NSMakeSize(rect.getWidth(),rect.getHeight())];
    if(plugView && attached)plugView->onSize(&rect);
}
- (void)dealloc {
    [araUpdates invalidate];
    if(plugView){if(attached)plugView->removed();plugView->setFrame(nullptr);plugView->release();}
}
@end
@interface JarasAudioUnitEditorController : NSViewController
@property(nonatomic, copy) void (^resizeEditor)(NSSize);
@end
@implementation JarasAudioUnitEditorController
- (void)preferredContentSizeDidChangeForViewController:(NSViewController *)child {
    [super preferredContentSizeDidChangeForViewController:child];
    if (self.resizeEditor) self.resizeEditor(child.preferredContentSize);
}
@end

@interface JarasAudioUnitEditorView : NSView {
@public
    std::shared_ptr<Instance> instance;
}
- (void)bindInstance:(std::shared_ptr<Instance>)replacement;
@end
static NSHashTable<JarasAudioUnitEditorView *> *audioUnitEditors() {
    static NSHashTable<JarasAudioUnitEditorView *> *views = [NSHashTable weakObjectsHashTable];
    return views;
}
@implementation JarasAudioUnitEditorView {
    NSViewController *_editor;
    JarasAudioUnitEditorController *_container;
    AUParameterObserverToken _observer;
    NSTimer *_editTimer;
}
- (void)resizeEditor:(NSSize)size {
    if (!std::isfinite(size.width) || !std::isfinite(size.height)
        || size.width <= 0 || size.height <= 0 || NSEqualSizes(size, self.frame.size)) return;
    self.frameSize = size;
    [[NSNotificationCenter defaultCenter] postNotificationName:@"CatLivePluginEditorSizeChanged" object:self];
}
- (void)childFrameChanged:(NSNotification *)notification {
    NSView *child = notification.object;
    if (child == _editor.view) [self resizeEditor:child.frame.size];
}
- (void)stopObserving {
    if (_editor) {
        [[NSNotificationCenter defaultCenter] removeObserver:self
            name:NSViewFrameDidChangeNotification object:_editor.view];
    }
    [_editTimer invalidate];
    _editTimer = nil;
    if (_observer) {
        [instance->audioUnit->tree removeParameterObserver:_observer];
        _observer = nullptr;
    }
}
- (void)bindInstance:(std::shared_ptr<Instance>)replacement {
    [self stopObserving];
    [_editor.view removeFromSuperview];
    [_editor removeFromParentViewController];
    [_container.view removeFromSuperview];
    _editor = nil;
    _container = nil;
    instance = replacement;
    if (instance->ara) instance->ara->selectTrack();
    __weak JarasAudioUnitEditorView *weakView = self;
    [replacement->audioUnit->unit requestViewControllerWithCompletionHandler:^(NSViewController *editor) {
        dispatch_async(dispatch_get_main_queue(), ^{
            JarasAudioUnitEditorView *view = weakView;
            if (!view || view->instance != replacement || !editor) return;
            NSSize size = editor.preferredContentSize;
            if (size.width <= 0 || size.height <= 0) size = editor.view.frame.size;
            view->_editor = editor;
            view->_container = [JarasAudioUnitEditorController new];
            view->_container.view = [[NSView alloc] initWithFrame:view.bounds];
            view->_container.view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [view->_container addChildViewController:editor];
            editor.view.frame = view->_container.view.bounds;
            editor.view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [view->_container.view addSubview:editor.view];
            [view addSubview:view->_container.view];
            [view resizeEditor:size];
            view->_container.resizeEditor = ^(NSSize newSize) { [weakView resizeEditor:newSize]; };
            editor.view.postsFrameChangedNotifications = YES;
            [[NSNotificationCenter defaultCenter] addObserver:view selector:@selector(childFrameChanged:)
                name:NSViewFrameDidChangeNotification object:editor.view];
        });
    }];
    auto edited = std::make_shared<std::atomic<bool>>(false);
    _observer = [replacement->audioUnit->tree tokenByAddingParameterObserver:^(AUParameterAddress address, AUValue value) {
        edited->store(true, std::memory_order_relaxed);
    }];
    _editTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
        auto view = weakView;
        if (view) {
            const bool araEdited = view->instance->ara && view->instance->ara->poll();
            if (edited->exchange(false) || araEdited) view->instance->notifyEdit();
        }
        if (!view) [timer invalidate];
    }];
}
- (void)dealloc { [self stopObserving]; }
@end

// A VST2 editor attaches its own Cocoa view to this parent through effEditOpen.
@interface JarasVST2EditorView : NSView {
@public
    std::shared_ptr<Instance> instance;
}
- (void)bindInstance:(std::shared_ptr<Instance>)replacement;
@end
static NSHashTable<JarasVST2EditorView *> *vst2Editors() {
    static NSHashTable<JarasVST2EditorView *> *views = [NSHashTable weakObjectsHashTable];
    return views;
}
@implementation JarasVST2EditorView {
    NSTimer *_idle;
    BOOL _open;
}
- (BOOL)isFlipped { return YES; }
- (void)resizeEditor:(NSSize)size {
    if (!std::isfinite(size.width) || !std::isfinite(size.height)
        || size.width <= 0 || size.height <= 0 || NSEqualSizes(size, self.frame.size)) return;
    self.frameSize = size;
    [[NSNotificationCenter defaultCenter] postNotificationName:@"CatLivePluginEditorSizeChanged" object:self];
}
- (void)closeEditor {
    [_idle invalidate]; _idle = nil;
    if (_open && instance && instance->vst2) {
        instance->vst2->resizeEditor = nullptr;
        instance->vst2->dispatch(vst2abi::op::editClose);
    }
    _open = NO;
    for (NSView *child in [self.subviews copy]) [child removeFromSuperview];
}
- (void)openEditor {
    if (_open || !self.window || !instance || !instance->vst2) return;
    auto plugin = instance->vst2.get();
    __weak JarasVST2EditorView *weakView = self;
    plugin->resizeEditor = [weakView](int width, int height) {
        JarasVST2EditorView *view = weakView;
        if (view) [view resizeEditor:NSMakeSize(width, height)];
    };
    plugin->dispatch(vst2abi::op::editOpen, 0, 0, (__bridge void *)self);
    _open = YES;
    NSSize size;
    if (plugin->editorSize(size)) [self resizeEditor:size];
    _idle = [NSTimer scheduledTimerWithTimeInterval:1.0 / 30 repeats:YES block:^(NSTimer *timer) {
        JarasVST2EditorView *view = weakView;
        if (!view) { [timer invalidate]; return; }
        if (!view->_open || !view->instance || !view->instance->vst2) return;
        view->instance->vst2->dispatch(vst2abi::op::editIdle);
        if (view->instance->vst2->consumeEdited()) view->instance->notifyEdit();
    }];
}
- (void)bindInstance:(std::shared_ptr<Instance>)replacement {
    [self closeEditor];
    instance = std::move(replacement);
    [self openEditor];
}
- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (!self.window) { [self closeEditor]; return; }
    // Open after the panel is on screen, as with VST3 editors.
    dispatch_async(dispatch_get_main_queue(), ^{ [self openEditor]; });
}
- (void)dealloc { [self closeEditor]; }
@end

static void replaceNativeEditors(std::shared_ptr<Instance> previous,std::shared_ptr<Instance> replacement){
    if(!previous->hasNativeEditor.load())return;
    auto rebind=^{
        if (previous->vst2 && replacement->vst2) {
            for (JarasVST2EditorView *view in vst2Editors().allObjects) if (view->instance == previous) {
                replacement->hasNativeEditor = true;
                [view bindInstance:replacement];
            }
            return;
        }
        if (previous->audioUnit && replacement->audioUnit) {
            for (JarasAudioUnitEditorView *view in audioUnitEditors().allObjects) if (view->instance == previous) {
                replacement->hasNativeEditor = true;
                [view bindInstance:replacement];
            }
            return;
        }
        for(JarasVSTEditorView *view in nativeEditors().allObjects)if(view->instance==previous){
            replacement->hasNativeEditor=true;[view replaceInstance:replacement];
        }
    };
    if(NSThread.isMainThread)rebind();else dispatch_async(dispatch_get_main_queue(),rebind);
}

@implementation JarasVST3
+ (NSArray<NSDictionary *> *)installedAudioUnits {
    NSMutableArray *plugins = [NSMutableArray array];
    AVAudioUnitComponentManager *manager = AVAudioUnitComponentManager.sharedAudioUnitComponentManager;
    for (OSType type : {kAudioUnitType_Effect, kAudioUnitType_MusicEffect, kAudioUnitType_MusicDevice}) {
        const AudioComponentDescription query{type, 0, 0, 0, 0};
        for (AVAudioUnitComponent *unit in [manager componentsMatchingDescription:query]) {
            const auto d = unit.audioComponentDescription;
            if (d.componentManufacturer == 'Jara') continue;
            // AUv3 units (async instantiation) are created out of process by
            // instantiateHostedAudioUnit; the graph builder waits for them.
            NSString *identity = [NSString stringWithFormat:@"AU-%08X-%08X-%08X",
                                  d.componentType, d.componentSubType, d.componentManufacturer];
            NSString *category = type == kAudioUnitType_MusicDevice ? @"Instrument|Audio Units" : @"Fx|Audio Units";
            [plugins addObject:@{@"classID":identity, @"name":unit.name, @"path": [@"au://" stringByAppendingString:identity],
                                 @"vendor":unit.manufacturerName, @"category":category}];
        }
    }
    return plugins;
}
+ (NSArray<NSDictionary *> *)scan:(NSString *)path error:(NSError **)error {
    try {
        if ([path.pathExtension.lowercaseString isEqualToString:@"vst"]) return HostedVST2::scan(path);
        // A rescan can run while a live/offline instance still owns this
        // bundle. Share ownership: unloading a separate scan Module would
        // invalidate the active processor's factory and executable code.
        auto module = loadModule(path);
        auto f2 = query<IPluginFactory2>(module->factory);
        auto f3 = query<IPluginFactory3>(module->factory);
        PFactoryInfo factoryInfo{};
        module->factory->getFactoryInfo(&factoryInfo);
        std::unordered_set<std::string> araNames;
        const auto count = module->factory->countClasses();
        for (int index = 0; index < count; ++index) {
            PClassInfo info{};
            if (module->factory->getClassInfo(index, &info) == kResultOk &&
                strcmp(info.category, kARAMainFactoryClass) == 0) araNames.emplace(info.name);
        }
        NSMutableArray *result = [NSMutableArray array];
        for (int index = 0; index < count; ++index) {
            PClassInfo info{};
            if (module->factory->getClassInfo(index, &info) != kResultOk ||
                strcmp(info.category, kVstAudioEffectClass)) continue;
            NSString *name = @(info.name);
            NSString *vendor = @(factoryInfo.vendor);
            NSString *category = @"";
            PClassInfo2 extra{};
            auto factory2 = f2 ? f2 : static_cast<IPluginFactory2 *>(f3);
            if (factory2 && factory2->getClassInfo2(index, &extra) == kResultOk) {
                if (extra.vendor[0]) vendor = @(extra.vendor);
                category = @(extra.subCategories);
            }
            PClassInfoW unicode{};
            if (f3 && f3->getClassInfoUnicode(index, &unicode) == kResultOk) {
                if (unicode.name[0]) name = text(unicode.name);
                if (unicode.vendor[0]) vendor = text(unicode.vendor);
                if (unicode.subCategories[0]) category = @(unicode.subCategories);
            }
            char uid[33]{};
            FUID(info.cid).toString(uid);
            [result addObject:@{@"classID": @(uid), @"name": name, @"path": path,
                                @"vendor": vendor, @"category": category,
                                @"supportsARA": @(araNames.count(info.name) != 0)}];
        }
        if (f2) f2->release();
        if (f3) f3->release();
        return result;
    } catch (const std::exception &exception) {
        if (error) *error = failure(exception);
        return @[];
    }
}
+ (AVAudioUnitEffect *)makeNode {static dispatch_once_t once;AudioComponentDescription d={kAudioUnitType_Effect,'JLV3','Jara',0,0};dispatch_once(&once,^{[AUAudioUnit registerSubclass:JarasVSTAudioUnit.class asComponentDescription:d name:@"CatLive VST3" version:1];});return [[AVAudioUnitEffect alloc]initWithAudioComponentDescription:d];}
+ (BOOL)configure:(AVAudioUnitEffect *)node plugins:(NSArray<NSDictionary *> *)plugins error:(NSError **)error {
    auto &k=((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel;
    try {
        if(plugins.count==0){k.replace(nullptr);return YES;}
        auto next=std::make_unique<Chain>();
        std::vector<std::pair<std::shared_ptr<Instance>,std::shared_ptr<Instance>>> replacements;
        const double rate=[node outputFormatForBus:0].sampleRate;
        const bool offline=node.AUAudioUnit.isRenderingOffline;
        const int processMode=offline?kOffline:kRealtime;
        k.sampleRate=rate;
        for(NSDictionary *spec in plugins){
            auto previous=k.find(spec[@"id"]),i=previous;
            NSDictionary *replacement=nil;
            NSDictionary *timeline = spec[@"araTimeline"];
            const bool changedARATimeline = i && (i->ara || !i->araTimeline) &&
                timeline != i->araTimeline && ![timeline isEqualToDictionary:i->araTimeline];
            // State restoration is arbitrary plugin code. Never run setState
            // on the processor concurrently serving the render callback.
            if(!i||![i->classID isEqualToString:spec[@"classID"]]||fabs(i->rate-rate)>0.01||i->processMode!=processMode||changedARATimeline)replacement=spec;
            else replacement=i->replacementSpec(spec);
            if(replacement){
                if (previous && previous->ara && [previous->classID isEqualToString:spec[@"classID"]] &&
                    (spec[@"araState"] == previous->appliedARAState || [spec[@"araState"] isEqualToString:previous->appliedARAState])) {
                    NSString *liveArchive = previous->ara->state();
                    if (!liveArchive) throw std::runtime_error("Could not preserve the current ARA edits.");
                    if (liveArchive.length) {
                        NSMutableDictionary *updated = [replacement mutableCopy];
                        updated[@"araState"] = liveArchive;
                        replacement = updated;
                    }
                }
                i=std::make_shared<Instance>(replacement,rate,offline);
                i->appliedComponent=spec[@"componentState"];i->appliedController=spec[@"controllerState"];
                i->appliedARAState=spec[@"araState"];
                if(previous && [previous->classID isEqualToString:i->classID]){
                    i->edited=previous->edited;i->parameterEdited=previous->parameterEdited;
                    i->hasNativeEditor=previous->hasNativeEditor.load();
                    i->midiPerformance=previous->midiPerformance;i->resumeMIDI=true;
                    replacements.emplace_back(previous,i);
                }
            }
            const bool bypass=[spec[@"bypassed"]boolValue];
            if(bypass!=i->bypass.load())i->midiPerformance->panic=true;
            i->bypass=bypass;next->instances.push_back(i);
        }
        k.replace(std::move(next));
        for(auto &pair:replacements){
            pair.first->editCallbacksActive->store(false);
            replaceNativeEditors(pair.first,pair.second);
        }
        return YES;
    }catch(const std::exception &e){if(error)*error=failure(e);return NO;}
}
+ (void)setSequence:(AVAudioUnitEffect *)node notes:(NSArray<NSDictionary *> *)notes { ((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.sequence.setNotes(catMIDINotes(notes)); }
+ (void)setSequence:(AVAudioUnitEffect *)node notes:(NSArray<NSDictionary *> *)notes preserveHeld:(BOOL)preserveHeld { ((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.sequence.setNotes(catMIDINotes(notes),preserveHeld); }
+ (void)sequenceClock:(AVAudioUnitEffect *)node head:(int)head position:(double)position clock:(double)clock running:(BOOL)running loopStart:(double)start loopEnd:(double)end { ((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.sequence.configure(head,position,clock,running,start,end); }
// Sem REC nem I a pista não manda atividade MIDI aos plugins (nota, CC, pitch
// bend, program...). Só passa o que encerra um som já tocando: note-off,
// pedal de sustain solto e All Notes/Sound Off.
static bool jarasMIDIReleasesWhileDisarmed(unsigned char status, unsigned char data1, unsigned char data2) {
    const auto type = status & 0xf0;
    return type == 0x80 || (type == 0x90 && data2 == 0) ||
           (type == 0xb0 && ((data1 == 64 && data2 < 64) || data1 == 120 || data1 == 123));
}
+ (void)sendMIDI:(AVAudioUnitEffect *)node status:(unsigned char)status data1:(unsigned char)data1 data2:(unsigned char)data2 {auto &k=((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel;if(!k.current)return;const bool open=k.instrumentMIDIInput.load()||jarasMIDIReleasesWhileDisarmed(status,data1,data2);if(open)for(auto &i:k.current->instances)i->enqueue(status,data1,data2);}
+ (void)instrumentMIDIInput:(AVAudioUnitEffect *)node enabled:(BOOL)enabled {auto &k=((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel;k.instrumentMIDIInput.store(enabled);}
+ (void)araPlayback:(AVAudioUnitEffect *)node allowed:(BOOL)allowed {
    auto &kernel = ((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel;
    if (kernel.current) for (auto &instance : kernel.current->instances)
        instance->araPlaybackAllowed.store(allowed, std::memory_order_relaxed);
}
+ (void)silence:(AVAudioUnitEffect *)node {auto &k=((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel;if(k.current)for(auto &i:k.current->instances)i->midiPerformance->panic=true;}
+ (void)transport:(AVAudioUnitEffect *)node position:(double)position tempo:(double)tempo beats:(int)beats unit:(int)unit playing:(BOOL)playing {
    auto &k=((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel;
    k.transportClock.publish(position,NAN,playing,0,0,tempo,beats,unit);
}
+ (void)transportClock:(AVAudioUnitEffect *)node position:(double)position clock:(double)clock playing:(BOOL)playing loopStart:(double)start loopEnd:(double)end {
    ((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.transportClock.publish(position,clock,playing,start,end);
}
+ (void)setTempoMap:(AVAudioUnitEffect *)node points:(NSArray<NSDictionary *> *)points {
    auto &k=((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel;
    std::vector<jaras::PluginTempoMap::Point> values;values.reserve(points.count);
    for(NSDictionary *p in points)values.push_back({[p[@"seconds"] doubleValue],[p[@"bpm"] doubleValue],[p[@"beats"] intValue],[p[@"unit"] intValue],[p[@"bpmSlope"] doubleValue]});
    auto next=std::make_unique<jaras::PluginTempoMap>(std::move(values));
    if(k.tempoMap)k.retiredTempos.emplace_back();
    if(k.tempoMap)k.retiredTempos.back()=std::move(k.tempoMap);
    k.tempoMap=std::move(next);k.publishedTempo.store(k.tempoMap.get());
    if(k.readers.load()==0)k.retiredTempos.clear();
}
+ (void)onEdit:(AVAudioUnitEffect *)node identifier:(NSString *)id action:(void (^)(void))action {auto i=((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.find(id);if(i)i->edited=[action copy];}
+ (BOOL)isPluginLoaded:(AVAudioUnitEffect *)node identifier:(NSString *)id {return ((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.find(id)!=nullptr;}
+ (NSDictionary *)state:(AVAudioUnitEffect *)node identifier:(NSString *)id {auto i=((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.find(id);return i?i->state():nil;}
+ (void)rememberCapturedState:(AVAudioUnitEffect *)node identifier:(NSString *)id component:(NSString *)component controller:(NSString *)controller ara:(NSString *)ara {
    auto i=((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.find(id);
    // Called on the control thread only after the owner persists this live
    // snapshot. Do not call setState, reread transient state, or touch DSP.
    if(i){i->appliedComponent=component;i->appliedController=controller;i->appliedARAState=ara;i->retainedARAState=ara;}
}
+ (void)onParameterEdit:(AVAudioUnitEffect *)node identifier:(NSString *)id action:(void (^)(unsigned int,double,BOOL))action {auto i=((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.find(id);if(i)i->parameterEdited=[action copy];}
+ (float)gainReduction:(AVAudioUnitEffect *)node identifier:(NSString *)id {
    auto instance = ((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.find(id);
    if (!instance || !instance->reduction.supported()) return -1.f;
    return instance->bypass.load() ? 0.f : instance->reduction.read();
}
+ (NSArray<NSDictionary *> *)parameters:(AVAudioUnitEffect *)node identifier:(NSString *)id {
    auto unit = ((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.find(id);
    if (unit && unit->vst2) {
        NSMutableArray *result = [NSMutableArray array];
        for (int index = 0; index < unit->vst2->paramCount; ++index)
            [result addObject:@{@"id":@(index), @"name":unit->vst2->parameterName(index), @"value":@(unit->vst2->parameterValue(index))}];
        return result;
    }
    if (unit && unit->audioUnit) {
        NSMutableArray *result = [NSMutableArray array];
        const auto &parameters = unit->audioUnit->parameters;
        for (unsigned index = 0; index < parameters.size(); ++index) {
            AUParameter *p = parameters[index];
            [result addObject:@{@"id":@(index), @"name":p.displayName,
                                @"value":@(HostedAudioUnit::normalized(p, p.value))}];
        }
        return result;
    }
    auto i=((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.find(id);NSMutableArray *result=[NSMutableArray array];if(i&&i->controller)for(int n=0;n<i->paramCount;n++){ParameterInfo p{};i->controller->getParameterInfo(n,p);if(p.flags&ParameterInfo::kIsReadOnly)continue;[result addObject:@{@"id":@(p.id),@"name":text(p.title),@"value":@(i->controller->getParamNormalized(p.id))}];}return result;}
+ (void)setParameter:(AVAudioUnitEffect *)node identifier:(NSString *)id parameter:(unsigned int)param value:(double)value {
    auto unit = ((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.find(id);
    if (unit && unit->vst2) { unit->vst2->setParameter(int(param), value); return; }
    if (unit && unit->audioUnit) {
        const auto &parameters = unit->audioUnit->parameters;
        if (param < parameters.size()) {
            AUParameter *p = parameters[param];
            p.value = p.minValue + std::clamp(value, 0., 1.) * (p.maxValue - p.minValue);
        }
        return;
    }
    auto i=((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.find(id);if(i&&i->controller){value=std::clamp(value,0.,1.);i->controller->setParamNormalized(param,value);i->queueParameter(param,value);}}
+ (NSView *)editor:(AVAudioUnitEffect *)node identifier:(NSString *)identifier {
    auto instance = ((JarasVSTAudioUnit *)node.AUAudioUnit)->kernel.find(identifier);
    if (instance && instance->vst2) {
        if (!instance->vst2->hasEditor()) return nil;
        NSSize size = NSMakeSize(740, 560);
        instance->vst2->editorSize(size);
        auto view = [[JarasVST2EditorView alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
        view->instance = instance;
        instance->hasNativeEditor = true;
        [vst2Editors() addObject:view];
        return view;
    }
    if (instance && instance->audioUnit) {
        if (!instance->audioUnit->unit.providesUserInterface) return nil;
        auto view = [[JarasAudioUnitEditorView alloc] initWithFrame:NSMakeRect(0, 0, 720, 520)];
        [view bindInstance:instance];
        instance->hasNativeEditor = true;
        [audioUnitEditors() addObject:view];
        return view;
    }
    if (!instance || !instance->controller) return nil;
    auto plugin = instance->controller->createView(ViewType::kEditor);
    if (!plugin) return nil;
    if (plugin->isPlatformTypeSupported(kPlatformTypeNSView) != kResultOk) { plugin->release(); return nil; }
    ViewRect rect{};
    plugin->getSize(&rect);
    NSSize size = NSMakeSize(rect.getWidth() > 0 ? rect.getWidth() : 740, rect.getHeight() > 0 ? rect.getHeight() : 560);
    auto view = [[JarasVSTEditorView alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
    view->instance = instance; view->plugView = plugin; view->frame = std::make_unique<Frame>(view);
    plugin->setFrame(view->frame.get());
    instance->hasNativeEditor=true;[nativeEditors() addObject:view];
    return view;
}
@end
// Scan in an isolated process before SwiftUI, login or an audio device exists.
static void scanEntry(){@autoreleasepool{
    auto args=NSProcessInfo.processInfo.arguments;
    if(args.count==4&&[args[1]isEqualToString:@"--scan-vst3"]){
        NSError *error=nil;auto result=[JarasVST3 scan:args[2] error:&error];
        auto data=[NSJSONSerialization dataWithJSONObject:@{@"plugins":result,@"error":error.localizedDescription?:@""} options:0 error:nil];
        [data writeToFile:args[3] atomically:YES];exit(error?1:0);
    }
    if(args.count==4&&[args[1]isEqualToString:@"--inspect-vst3"]){
        NSMutableArray *parameters=[NSMutableArray array];NSString *error=@"";
        try {
            auto data=[NSData dataWithContentsOfFile:args[2]];
            id spec=data?[NSJSONSerialization JSONObjectWithData:data options:0 error:nil]:nil;
            if(![spec isKindOfClass:NSDictionary.class])throw std::runtime_error("Invalid VST3 import request.");
            auto instance=std::make_unique<Instance>(spec,48000,false);
            if(instance->controller)for(int n=0;n<instance->paramCount;n++){
                ParameterInfo p{};
                if(instance->controller->getParameterInfo(n,p)==kResultOk)
                    [parameters addObject:@{@"index":@(n),@"id":@(p.id),@"name":text(p.title),@"readOnly":@((p.flags&ParameterInfo::kIsReadOnly)!=0),@"value":@(instance->controller->getParamNormalized(p.id))}];
            }
        } catch(const std::exception &exception){error=@(exception.what());}
        auto result=[NSJSONSerialization dataWithJSONObject:@{@"parameters":parameters,@"error":error} options:0 error:nil];
        [result writeToFile:args[3] atomically:YES];exit(error.length?1:0);
    }
}}
// Ordered initialization keeps the host FUIDs and module cache alive before
// import inspection creates a processor. This exits before SwiftUI, login or
// opening any audio device.
struct IsolatedVST3Entry { IsolatedVST3Entry() { scanEntry(); } };
static IsolatedVST3Entry isolatedVST3Entry;
#endif
