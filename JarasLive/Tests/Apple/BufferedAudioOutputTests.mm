#include "../../Apple/Bridge/JarasEffects.mm"
#include <cassert>
#include <iostream>

// Exercise the production control path with a synthetic HAL endpoint.
@interface BufferedHardwareFixture : NSObject
@property (nonatomic) AVAudioFormat *format;
@property (nonatomic) AVAudioEngine *owner;
@property (nonatomic) BOOL rejectConnection;
@property (nonatomic) BOOL running;
@property (nonatomic) unsigned starts;
@property (nonatomic) unsigned stops;
@end
@implementation BufferedHardwareFixture
- (instancetype)init {
    if ((self = [super init])) { _owner = [AVAudioEngine new]; }
    return self;
}
- (id)outputNode { return self; }
- (AVAudioFormat *)outputFormatForBus:(AVAudioNodeBus)bus { return self.format; }
- (AVAudioMixerNode *)mainMixerNode { return self.owner.mainMixerNode; }
- (void)attachNode:(AVAudioNode *)node { [self.owner attachNode:node]; }
- (void)detachNode:(AVAudioNode *)node { [self.owner detachNode:node]; }
- (void)connect:(AVAudioNode *)source to:(AVAudioNode *)target format:(AVAudioFormat *)format {
    if (self.rejectConnection) {
        @throw [NSException exceptionWithName:@"RouteDisappeared" reason:@"Simulated USB disconnect" userInfo:nil];
    }
}
- (BOOL)isRunning { return self.running; }
- (BOOL)startAndReturnError:(NSError **)error { self.running = YES; ++_starts; return YES; }
- (void)stop { if (self.running) ++_stops; self.running = NO; }
@end

static void verifyBufferedReconnect() {
    auto hardware = [BufferedHardwareFixture new];
    auto graph = [AVAudioEngine new];
    auto driver = [[JarasBufferedAudioOutput alloc] initWithEngine:graph hardwareEngine:(AVAudioEngine *)hardware];
    hardware.format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100 channels:2];
    NSError *error = nil;
    assert([driver configureAndReturnError:&error] && !error);
    const auto configuredNodes = hardware.owner.attachedNodes.count;
    hardware.format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
    hardware.rejectConnection = YES;
    assert(![driver configureAndReturnError:&error] && error);
    assert(driver.configuredHardwareChannels == 0);
    assert(hardware.owner.attachedNodes.count + 1 == configuredNodes);
    // Reconnecting with the original rate must rebuild the source and observer.
    hardware.format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100 channels:2];
    hardware.rejectConnection = NO; error = nil;
    assert([driver configureAndReturnError:&error].sampleRate == 44100 && !error);
    assert(driver.configuredHardwareChannels == 2 && hardware.owner.attachedNodes.count == configuredNodes);
    puts("BUFFERED_HARDWARE_DISCONNECT_DURING_CONNECT_RETRY_OK");
}

static void verifyGraphSuspensionKeepsHardwareRunning() {
    auto hardware = [BufferedHardwareFixture new];
    auto graph = [AVAudioEngine new];
    auto driver = [[JarasBufferedAudioOutput alloc] initWithEngine:graph hardwareEngine:(AVAudioEngine *)hardware];
    hardware.format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100 channels:2];
    NSError *error = nil;
    assert([driver configureAndReturnError:&error] && !error);
    assert([graph startAndReturnError:&error]);
    assert([driver startAndReturnError:&error]);
    [driver suspendGraph];
    [graph stop];
    assert(hardware.running && hardware.starts == 1 && hardware.stops == 0);
    assert(driver.renderTime == nil);
    assert([graph startAndReturnError:&error]);
    assert([driver startAndReturnError:&error]);
    assert(hardware.running && hardware.starts == 1 && hardware.stops == 0);
    [driver stop];
    assert(!hardware.running && hardware.stops == 1);
    puts("BUFFERED_GRAPH_RESTART_PRESERVES_HARDWARE_SESSION_OK");
}

static void verifyBufferedPartialRender() {
    auto format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
    auto pcm = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:512];
    auto out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:512];
    BufferedAudioState state(2, 48000);
    // Put the returned prefix and the missing suffix on opposite sides of the ring.
    state.readFrame = state.writeFrame = BufferedAudioState::capacity - 64;
    AVAudioEngineManualRenderingBlock render = ^AVAudioEngineManualRenderingStatus(AVAudioFrameCount frames, AudioBufferList *abl, OSStatus *error) {
        *error = noErr;
        for (unsigned ch=0; ch<2; ++ch) {
            float *samples = static_cast<float *>(abl->mBuffers[ch].mData);
            std::fill_n(samples, frames, .9f);
            std::fill_n(samples, 96, ch ? -.25f : .25f);
            abl->mBuffers[ch].mDataByteSize = 96 * sizeof(float);
        }
        return AVAudioEngineManualRenderingStatusInsufficientDataFromInputNode;
    };
    state.produce(nil, render, pcm, 256);
    AudioTimeStamp stamp{};
    state.consume(&stamp, 256, out.mutableAudioBufferList);
    for (unsigned ch=0; ch<2; ++ch) for (unsigned n=0; n<256; ++n) {
        assert(out.floatChannelData[ch][n] == (n < 96 ? (ch ? -.25f : .25f) : 0));
    }
    assert(state.graphSample == 96 && state.readFrame == BufferedAudioState::capacity + 192);
    puts("BUFFERED_PARTIAL_RENDER_PRESERVES_OTHER_SOURCES_AND_SILENCES_ONLY_MISSING_FRAMES_OK");
}

int main() {
    @autoreleasepool {
        verifyBufferedPartialRender();
        verifyBufferedReconnect();
        verifyGraphSuspensionKeepsHardwareRunning();
        auto engine = [[AVAudioEngine alloc] init];
        auto format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
        NSError *error = nil;
        assert([engine enableManualRenderingMode:AVAudioEngineManualRenderingModeRealtime
            format:format maximumFrameCount:4096 error:&error]);
        auto pcm = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:BufferedAudioState::maximumBlock];
        BufferedAudioState state(2,48000);
        __block int64_t written=0;
        auto expected=[](int64_t frame) { return .1f + float(frame%1024)/2048; };
        AVAudioEngineManualRenderingBlock render=^AVAudioEngineManualRenderingStatus(AVAudioFrameCount frames, AudioBufferList *out, OSStatus *status) {
            for(unsigned ch=0;ch<2;++ch) {
                auto *samples=static_cast<float *>(out->mBuffers[ch].mData);
                for(unsigned n=0;n<frames;++n) samples[n]=expected(written+n)*(ch ? -1 : 1);
            }
            written+=frames; *status=noErr;
            return AVAudioEngineManualRenderingStatusSuccess;
        };
        auto prepare=[&] { state.produce(engine,render,pcm); };
        auto output=[[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:4096];
        auto consume=[&](unsigned frames, bool silence=false) {
            const auto first=state.readFrame.load();
            AudioTimeStamp stamp{}; stamp.mFlags=kAudioTimeStampHostTimeValid;
            stamp.mHostTime=[AVAudioTime hostTimeForSeconds:10+double(first)/48000];
            assert(state.consume(&stamp,frames,output.mutableAudioBufferList)==noErr);
            for(unsigned ch=0;ch<2;++ch) for(unsigned n=0;n<frames;++n) {
                const auto value=output.floatChannelData[ch][n];
                const auto wanted=silence ? 0 : expected(first+n)*(ch ? -1 : 1);
                assert(std::isfinite(value) && std::abs(value-wanted)<1e-7f);
            }
        };
        // Different hardware block sizes, including unaligned boundaries,
        // must preserve every source frame across repeated ring wraparound.
        // The first new-generation hardware slice after discarded output must
        // preserve every sample of a percussive attack, even on an empty ring.
        state.setPlaybackSourceCount(15);
        assert(state.renderFrames == 1024 && state.targetFrames() == 5120);
        state.generation.fetch_add(1);
        prepare();
        consume(1024);
        // The hardware keeps pulling while the graph producer is descheduled.
        while (state.writeFrame.load() - state.readFrame.load() < state.targetFrames()) prepare();
        for (int i = 0; i < 8; ++i) consume(512);
        assert(state.underruns == 0);
        state.setPlaybackSourceCount(120);
        const unsigned blocks[]={128,512,480,64,1024,256,2048,192};
        for(unsigned step=0;step<4000;++step) {
            // Change producer size on the live ring, preserving the original
            // hardware clock and every sample through both transitions.
            if(step==1000) { state.setPlaybackSourceCount(610); assert(state.renderFrames==4096 && state.targetFrames()==12288); }
            if(step==3000) { state.setPlaybackSourceCount(120); assert(state.renderFrames==2048 && state.targetFrames()==4096); }
            while(state.writeFrame.load()-state.readFrame.load()<state.targetFrames()) prepare();
            consume(blocks[step%8]);
        }
        assert(state.underruns.load()==0);
        // The stopped graph can keep the physical device clocked with
        // two callbacks of reserve, then grow the same ring at Play.
        state.standby = true;
        for (unsigned cycle=0; cycle<32; ++cycle) {
            while (state.writeFrame.load()-state.readFrame.load()<state.targetFrames()) prepare();
            consume(512);
        }
        const auto standbyFrames = state.writeFrame.load()-state.readFrame.load();
        assert(state.standbyQuantum()==512 && state.targetFrames()==1024 &&
            standbyFrames>=512 && standbyFrames<1024 && state.underruns==0);
        state.standby = false;
        while (state.writeFrame.load()-state.readFrame.load()<state.targetFrames()) prepare();
        consume(512);
        assert(state.targetFrames()==4096 && state.underruns==0);
        puts("BUFFERED_STANDBY_SHORT_RESERVE_GROWS_WITHOUT_DROPPING_FRAMES_OK");
        state.setPlaybackSourceCount(15);
        state.preparingSeek = true;
        for (unsigned cycle = 0; cycle < 32; ++cycle) {
            while (state.writeFrame.load()-state.readFrame.load() < state.targetFrames()) prepare();
            consume(512);
        }
        assert(state.renderFrames == 1024 && state.targetFrames() == 2048 && state.underruns == 0);
        state.maxRenderTicks.store(uint64_t(state.ticksPerSecond * 0.05));
        assert(state.targetFrames() == 5120);
        state.preparingSeek = false;
        state.setPlaybackSourceCount(120);
        puts("BUFFERED_LIVE_SEEK_RETAINS_PCM_QUANTUM_AND_SLOW_GRAPH_RESERVE_OK");
        // Even with PCM queued, every hardware callback emits silence while
        // the graph is suspended. It advances the device clock without pulling
        // the manual graph or reporting an underrun.
        state.setLiveMonitoring(true);
        state.graphSuspended = true;
        const auto suspendedWrites = state.writeFrame.load();
        const auto suspendedReads = state.readFrame.load();
        for (int i=0; i<8; ++i) {
            AudioTimeStamp callback{};
            state.renderHardwareSlice(&callback,512,engine,render,pcm);
            consume(512,true);
        }
        assert(state.writeFrame==suspendedWrites && state.readFrame==suspendedReads+4096 && state.underruns==0);
        state.graphSuspended = false;
        state.setLiveMonitoring(false);
        // The test signal is tied to the device epoch, not an item cursor.
        state.writeFrame.store(state.readFrame.load());
        written = state.readFrame.load();
        while (state.writeFrame.load()-state.readFrame.load()<state.targetFrames()) prepare();
        consume(512);
        puts("BUFFERED_SUSPENDED_GRAPH_HARDWARE_CALLBACKS_CLOCK_AND_SILENCE_OK");
        // Enter live monitoring with queued playback still audible. After draining it,
        // a live note must affect the very next device slice, including after a buffer
        // change or rate conversion. The PCM at the handoff must remain continuous.
        state.setLiveMonitoring(true);
        state.setPlaybackSourceCount(610);
        const auto originalQueue=state.writeFrame.load();
        for(unsigned cycle=0;cycle<300;++cycle) {
            const unsigned requests[]={512,32,128,480,137,256,50,1024};
            const auto frames=requests[cycle%8];
            const auto first=state.readFrame.load();
            AudioTimeStamp callback{}; callback.mFlags=kAudioTimeStampHostTimeValid;
            callback.mHostTime=[AVAudioTime hostTimeForSeconds:10+double(first)/48000];
            state.renderHardwareSlice(&callback,frames,engine,render,pcm);
            assert(state.writeFrame.load()==std::max(originalQueue,first+frames));
            consume(frames);
        }
        assert(state.underruns==0 && state.writeFrame.load()==state.readFrame.load());
        state.setLiveMonitoring(false);
        state.setPlaybackSourceCount(120);
        while(state.writeFrame.load()-state.readFrame.load()<state.targetFrames()) prepare();
        consume(512);
        assert(state.underruns==0);
        std::cout << "LIVE_INSTRUMENT_REAL_DEVICE_BUFFER_AND_CONTINUOUS_HANDOFF_OK\n";
        // Advance hardware through a stalled producer. Missing PCM is silent;
        // catching up must resume the original time instead of accumulating lag.
        while(state.readFrame.load()<state.writeFrame.load())
            consume(unsigned(std::min<int64_t>(4096,state.writeFrame.load()-state.readFrame.load())));
        for(unsigned n=0;n<10;++n) consume(4096,true);
        while(state.writeFrame.load()-state.readFrame.load()<state.targetFrames()) prepare();
        consume(512);
        assert(state.underruns.load()==10);
        auto stopFrame=state.readFrame.load();
        state.beginStop();
        AudioTimeStamp stamp{}; stamp.mFlags=kAudioTimeStampHostTimeValid;
        stamp.mHostTime=[AVAudioTime hostTimeForSeconds:10+double(stopFrame)/48000];
        assert(state.consume(&stamp,512,output.mutableAudioBufferList)==noErr);
        for(unsigned ch=0;ch<2;++ch) {
            for(unsigned n=0;n<512;++n) {
                const auto wanted=n<state.transitionLength ? expected(stopFrame+n)*(ch ? -1 : 1)*(1-float(n+1)/state.transitionLength) : 0;
                assert(std::abs(output.floatChannelData[ch][n]-wanted)<1e-7f);
            }
        }
        uint64_t host=0; int64_t frame=0;
        assert(state.hardwareClock.read(host,frame) && frame==stopFrame);
        const auto delta=[AVAudioTime secondsForHostTime:state.hostAt(frame+4800)-host];
        assert(std::abs(delta-.1)<1e-6);
        // The producer keeps running while the control side clears sources and
        // plugins. Nonzero intermediary graph output must never leak to hardware.
        for(unsigned cycle=0;cycle<12;++cycle) {
            while(state.writeFrame.load()-state.readFrame.load()<state.targetFrames())prepare();
            consume(512,true);
        }
        state.endStop();
        while(state.readFrame.load()<state.writeFrame.load())
            consume(unsigned(std::min<int64_t>(4096,state.writeFrame.load()-state.readFrame.load())),true);
        const auto restart=state.readFrame.load();
        written=restart;
        // The first post-cleanup pull drains any delayed route fade. It is not
        // fresh live audio yet, even though the cleanup hold has ended.
        prepare();consume(unsigned(state.renderFrames.load()),true);
        while(state.writeFrame.load()-state.readFrame.load()<state.targetFrames())prepare();
        consume(512);
        std::cout << "BUFFERED_OUTPUT_ADAPTIVE_QUANTUM_WRAP_UNDERRUN_RECOVERY_STOP_FADE_CLOCK_OK\n";
        std::cout << "BUFFERED_STOP_GATES_INTERMEDIATE_RESET_PCM_UNTIL_CLEAN_RESTART_OK\n";
        // Stop can begin and finish inside a single producer render. The
        // generation check must reject that mixed block after the hold expires.
        auto crossing=std::make_shared<BufferedAudioState>(2,48000);
        AVAudioEngineManualRenderingBlock crossingRender=^AVAudioEngineManualRenderingStatus(AVAudioFrameCount frames, AudioBufferList *out, OSStatus *status) {
            crossing->beginStop();
            for(unsigned ch=0;ch<2;++ch)std::fill_n(static_cast<float *>(out->mBuffers[ch].mData),frames,.9f);
            crossing->endStop();*status=noErr;
            return AVAudioEngineManualRenderingStatusSuccess;
        };
        crossing->produce(engine,crossingRender,pcm);
        assert(crossing->consume(&stamp,512,output.mutableAudioBufferList)==noErr);
        for(unsigned ch=0;ch<2;++ch)for(unsigned n=0;n<512;++n)assert(output.floatChannelData[ch][n]==0);
        std::cout << "BUFFERED_STOP_CROSSING_RENDER_REJECTS_MIXED_EPOCH_OK\n";

        // Read the real graph epoch from its render callback. Resetting the
        // engine and a rejected render must not invent an advancing timeline.
        auto clockEngine=[[AVAudioEngine alloc] init];
        assert([clockEngine enableManualRenderingMode:AVAudioEngineManualRenderingModeRealtime
            format:format maximumFrameCount:4096 error:&error]);
        auto source=[[AVAudioSourceNode alloc] initWithFormat:format renderBlock:
            ^OSStatus(BOOL *silent,const AudioTimeStamp *time,AVAudioFrameCount frames,AudioBufferList *out) {
                *silent=NO;
                for(unsigned ch=0;ch<out->mNumberBuffers;++ch)
                    std::fill_n(static_cast<float *>(out->mBuffers[ch].mData),frames,.1f);
                return noErr;
            }];
        [clockEngine attachNode:source];
        [clockEngine connect:source to:clockEngine.mainMixerNode format:format];
        [clockEngine connect:clockEngine.mainMixerNode to:clockEngine.outputNode format:format];
        auto clockState=std::make_shared<BufferedAudioState>(2,48000);
        auto unit=clockEngine.mainMixerNode.AUAudioUnit;
        auto token=[unit tokenByAddingRenderObserver:^(AudioUnitRenderActionFlags flags,
            const AudioTimeStamp *time,AVAudioFrameCount frames,NSInteger bus) {
            if(flags & kAudioUnitRenderAction_PreRender) clockState->observeGraphTime(time);
        }];
        assert([clockEngine startAndReturnError:&error]);
        pcm.frameLength=BufferedAudioState::block;
        auto graphRender=clockEngine.manualRenderingBlock;
        for(unsigned cycle=0;cycle<3;++cycle) {
            for(unsigned block=0;block<10;++block) {
                clockState->produce(clockEngine,graphRender,pcm);
                assert(clockState->failures.load()==cycle);
                assert(clockState->observedGraphTime);
                assert(clockState->graphSample==clockEngine.manualRenderingSampleTime);
            }
            const auto previous=clockState->graphSample;
            AVAudioEngineManualRenderingBlock rejected=^AVAudioEngineManualRenderingStatus(
                AVAudioFrameCount frames,AudioBufferList *out,OSStatus *status) {
                *status=noErr;
                return AVAudioEngineManualRenderingStatusCannotDoInCurrentContext;
            };
            clockState->produce(clockEngine,rejected,pcm);
            assert(clockState->graphSample==previous);
            [clockEngine reset];
            assert(clockEngine.manualRenderingSampleTime==0);
        }
        [clockEngine stop]; [unit removeRenderObserver:token];
        std::cout << "BUFFERED_OUTPUT_GRAPH_CLOCK_RESET_REJECTED_RENDER_OK\n";
    }
}
