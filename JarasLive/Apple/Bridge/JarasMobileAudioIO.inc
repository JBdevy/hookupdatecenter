// Included by JarasEffects.mm so every bridge/test target uses the same driver.
// AVAudioEngine remains a realtime DSP graph; only this small RemoteIO unit
// observes hardware. It has no AVAudioClock stream-format listener, which is
// the source of the iOS 16 USB-disconnect lock inversion.
@implementation JarasMobileAudioOutput {
    AVAudioEngine *_engine;
    AVAudioEngineManualRenderingBlock _render;
    AVAudioPCMBuffer *_fallbackOutput; // RemoteIO may ask the callback to supply its own buffers.
    unsigned _configuredChannels, _maximumFrames;
    AudioUnit _unit;
    std::atomic<bool> _enabled;
    std::atomic<uint64_t> _sequence, _host;
    std::atomic<int64_t> _sample;
    std::atomic<uint64_t> _callbackCount, _failureCount, _lastCallbackHostTime, _lastSuccessfulRender;
    std::atomic<int32_t> _lastRenderStatus, _lastRenderError;
    double _rate, _ticksPerSecond;
}
- (instancetype)initWithEngine:(AVAudioEngine *)engine {
    if ((self = [super init])) {
        _engine = engine;
        _callbackCount.store(0); _failureCount.store(0); _lastCallbackHostTime.store(0);
        _lastRenderStatus.store(-999); _lastRenderError.store(noErr); _lastSuccessfulRender.store(0);
        mach_timebase_info_data_t base; mach_timebase_info(&base);
        _ticksPerSecond = 1e9 * base.denom / base.numer;
    }
    return self;
}
- (AVAudioTime *)renderTime {
    // Bounded snapshot: never spin on a preempted audio callback.
    for (unsigned attempt = 0; attempt < 3; ++attempt) {
        auto serial = _sequence.load(std::memory_order_acquire);
        if (serial & 1) continue;
        auto host = _host.load(std::memory_order_relaxed);
        auto sample = _sample.load(std::memory_order_relaxed);
        if (serial == _sequence.load(std::memory_order_acquire) && host && _rate > 0)
            return [[AVAudioTime alloc] initWithHostTime:host sampleTime:sample atRate:_rate];
    }
    return nil;
}
- (BOOL)isRunning {
#if TARGET_OS_IOS
    UInt32 value = 0, bytes = sizeof(value);
    return _unit && AudioUnitGetProperty(_unit, kAudioOutputUnitProperty_IsRunning,
                                         kAudioUnitScope_Global, 0, &value, &bytes) == noErr && value != 0;
#else
    return _engine.isRunning;
#endif
}
- (BOOL)hasStalled {
    if (!_enabled.load(std::memory_order_acquire)) return NO;
    const auto last = _lastSuccessfulRender.load(std::memory_order_relaxed);
    const auto now = mach_absolute_time();
    return last && now > last && double(now - last) > 1.5 * _ticksPerSecond;
}
- (NSDictionary<NSString *, id> *)diagnostics {
    // Only atomics are written by renderFrames. Querying the hardware and
    // allocating this dictionary happens exclusively on the control thread.
    UInt32 running = 0, bytes = sizeof(running);
    const OSStatus runningStatus = _unit
        ? AudioUnitGetProperty(_unit, kAudioOutputUnitProperty_IsRunning,
                               kAudioUnitScope_Global, 0, &running, &bytes)
        : kAudio_ParamError;
    return @{
        @"callbackCount": @(_callbackCount.load(std::memory_order_relaxed)),
        @"failureCount": @(_failureCount.load(std::memory_order_relaxed)),
        @"lastStatus": @(_lastRenderStatus.load(std::memory_order_relaxed)),
        @"lastError": @(_lastRenderError.load(std::memory_order_relaxed)),
        @"lastCallbackHostTime": @(_lastCallbackHostTime.load(std::memory_order_relaxed)),
        @"gated": @(!_enabled.load(std::memory_order_acquire)),
        @"engineRunning": @(_engine.isRunning),
        @"manualRendering": @(_engine.isInManualRenderingMode),
        @"manualSampleTime": @(_engine.isInManualRenderingMode ? _engine.manualRenderingSampleTime : 0),
        @"outputUnitPresent": @(_unit != NULL),
        @"outputUnitRunning": @(runningStatus == noErr && running != 0),
        @"outputUnitRunningStatus": @(runningStatus)
    };
}
- (AVAudioFormat *)configureWithSampleRate:(double)rate channels:(AVAudioChannelCount)channels error:(NSError **)error {
    if (!std::isfinite(rate) || rate <= 0 || !channels || channels > 1024) {
        if (error) *error = [NSError errorWithDomain:@"CatLive.MobileAudio" code:-50
            userInfo:@{NSLocalizedDescriptionKey:@"Audio output is unavailable"}];
        return nil;
    }
    const AVAudioFrameCount maximumSlice = 4096;
    AVAudioFormat *existing = _engine.manualRenderingFormat;
    const bool formatMatches = _engine.isInManualRenderingMode &&
        _engine.manualRenderingMode == AVAudioEngineManualRenderingModeRealtime &&
        existing.sampleRate == rate && existing.channelCount == channels &&
        existing.commonFormat == AVAudioPCMFormatFloat32 && !existing.isInterleaved &&
        _engine.manualRenderingMaximumFrameCount >= maximumSlice;
    if (formatMatches && _render && _configuredChannels == channels && _rate == rate)
        return _engine.manualRenderingFormat;
    if (_unit) {
        if (error) *error = [NSError errorWithDomain:@"CatLive.MobileAudio" code:-50
            userInfo:@{NSLocalizedDescriptionKey:@"Stop the transport before changing the audio device."}];
        return nil;
    }
    _render = nil;
    _configuredChannels = 0; _maximumFrames = 0;
    auto layout = [[AVAudioChannelLayout alloc] initWithLayoutTag:kAudioChannelLayoutTag_DiscreteInOrder | channels];
    AVAudioFormat *format = channels > 2
        ? [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channelLayout:layout]
        : [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:channels];
    if (!formatMatches) {
        if (_engine.isInManualRenderingMode) [_engine disableManualRenderingMode];
        if (![_engine enableManualRenderingMode:AVAudioEngineManualRenderingModeRealtime format:format maximumFrameCount:maximumSlice error:error]) return nil;
    }
    _fallbackOutput = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:_engine.manualRenderingMaximumFrameCount];
    if (!_fallbackOutput) {
        if (error) *error = [NSError errorWithDomain:@"CatLive.MobileAudio" code:kAudio_MemFullError
            userInfo:@{NSLocalizedDescriptionKey:@"Could not allocate audio output buffers"}];
        return nil;
    }
    _configuredChannels = channels; _maximumFrames = _fallbackOutput.frameCapacity;
    _rate = rate;
    _host.store(0); _sample.store(0);
    _render = _engine.manualRenderingBlock;
    return format;
}
- (OSStatus)renderFrames:(UInt32)frames time:(const AudioTimeStamp *)time flags:(AudioUnitRenderActionFlags *)flags buffers:(AudioBufferList *)data {
    _callbackCount.fetch_add(1, std::memory_order_relaxed);
    _lastCallbackHostTime.store(mach_absolute_time(), std::memory_order_relaxed);
    if (!_enabled.load(std::memory_order_acquire)) {
        for (unsigned n = 0; n < data->mNumberBuffers; ++n)
            if (data->mBuffers[n].mData) memset(data->mBuffers[n].mData, 0, data->mBuffers[n].mDataByteSize);
        *flags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }
    const auto requestedBytes = frames * sizeof(float); // The configured hardware format is planar float.
    if (frames > _maximumFrames || data->mNumberBuffers != _configuredChannels) {
        *flags |= kAudioUnitRenderAction_OutputIsSilence; return kAudio_ParamError;
    }
    for (unsigned n = 0; n < data->mNumberBuffers; ++n) {
        auto &channel = data->mBuffers[n];
        if (!channel.mData) {
            channel.mData = _fallbackOutput.floatChannelData[n];
            channel.mDataByteSize = UInt32(requestedBytes);
        } else if (channel.mDataByteSize < requestedBytes) {
            *flags |= kAudioUnitRenderAction_OutputIsSilence; return kAudio_ParamError;
        }
    }
    const auto first = _engine.manualRenderingSampleTime;
    const auto host = (time->mFlags & kAudioTimeStampHostTimeValid) ? time->mHostTime : mach_absolute_time();
    const auto previous = jaras::realtimeClock;
    jaras::realtimeClock = {host, double(first), _rate, _ticksPerSecond};
    OSStatus failure = noErr;
    const auto status = _render(frames, data, &failure);
    _lastRenderStatus.store(int32_t(status), std::memory_order_relaxed);
    _lastRenderError.store(failure, std::memory_order_relaxed);
    jaras::realtimeClock = previous;
    _sequence.fetch_add(1, std::memory_order_acq_rel);
    _sample.store(_engine.manualRenderingSampleTime, std::memory_order_relaxed);
    _host.store(host + uint64_t(frames / _rate * _ticksPerSecond), std::memory_order_relaxed);
    _sequence.fetch_add(1, std::memory_order_release);
    if (status == AVAudioEngineManualRenderingStatusSuccess && failure == noErr) {
        _lastSuccessfulRender.store(mach_absolute_time(), std::memory_order_relaxed);
    } else {
        _failureCount.fetch_add(1, std::memory_order_relaxed);
        // A short input can leave valid output from the other tracks. Keep that
        // prefix and give RemoteIO a full slice with the missing tail zeroed.
        const bool partial = status == AVAudioEngineManualRenderingStatusInsufficientDataFromInputNode && failure == noErr;
        bool anyPCM = false;
        for (unsigned n = 0; n < data->mNumberBuffers; ++n) {
            auto &channel = data->mBuffers[n];
            const size_t valid = partial && channel.mData ? std::min<size_t>(requestedBytes, channel.mDataByteSize) : 0;
            if (!channel.mData) channel.mData = _fallbackOutput.floatChannelData[n];
            auto *bytes = static_cast<uint8_t *>(channel.mData);
            std::memset(bytes + valid, 0, requestedBytes - valid);
            channel.mDataByteSize = UInt32(requestedBytes);
            anyPCM |= valid != 0;
        }
        if (anyPCM) _lastSuccessfulRender.store(mach_absolute_time(), std::memory_order_relaxed);
        else *flags |= kAudioUnitRenderAction_OutputIsSilence;
    }
    return noErr;
}
static OSStatus mobileOutputRender(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                                  UInt32 bus, UInt32 frames, AudioBufferList *data) {
    return [(__bridge JarasMobileAudioOutput *)context renderFrames:frames time:time flags:flags buffers:data];
}
- (BOOL)startAndReturnError:(NSError **)error {
    if (!_render) {
        if (error) *error = [NSError errorWithDomain:@"CatLive.MobileAudio" code:kAudioUnitErr_Uninitialized
            userInfo:@{NSLocalizedDescriptionKey:@"Audio graph is unavailable"}];
        return NO;
    }
#if TARGET_OS_IOS
    if (_unit && self.running && _enabled.load(std::memory_order_acquire)) return YES;
    if (_unit) [self stop];
    AudioComponentDescription description = {kAudioUnitType_Output, kAudioUnitSubType_RemoteIO, kAudioUnitManufacturer_Apple, 0, 0};
    OSStatus status = AudioComponentInstanceNew(AudioComponentFindNext(NULL, &description), &_unit);
    if (status == noErr) {
        UInt32 maximum = 4096;
        status = AudioUnitSetProperty(_unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maximum, sizeof(maximum));
    }
    if (status == noErr) {
        auto format = _engine.manualRenderingFormat;
        status = AudioUnitSetProperty(_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                      format.streamDescription, sizeof(AudioStreamBasicDescription));
        if (status == noErr) status = jaras::configureDiscreteOutputMap(_unit, format.channelCount);
    }
    if (status == noErr) {
        AURenderCallbackStruct callback = {mobileOutputRender, (__bridge void *)self};
        status = AudioUnitSetProperty(_unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, sizeof(callback));
    }
    if (status == noErr) status = AudioUnitInitialize(_unit);
    if (status == noErr) {
        _lastSuccessfulRender.store(mach_absolute_time(), std::memory_order_relaxed);
        _enabled.store(true, std::memory_order_release);
        status = AudioOutputUnitStart(_unit);
    }
    if (status == noErr) return YES;
    [self stop];
    if (error) *error = [NSError errorWithDomain:@"CatLive.MobileAudio" code:status
        userInfo:@{NSLocalizedDescriptionKey:@"Audio output is unavailable"}];
    return NO;
#else
    _enabled.store(true, std::memory_order_release);
    return YES; // Test harness supplies the hardware callback's timestamps.
#endif
}
- (void)gate { _enabled.store(false, std::memory_order_release); }
- (void)stop {
    [self gate];
    if (_unit) {
        AudioOutputUnitStop(_unit);
        AudioUnitUninitialize(_unit);
        AudioComponentInstanceDispose(_unit);
        _unit = NULL;
    }
    _lastSuccessfulRender.store(0, std::memory_order_relaxed);
    _sequence.fetch_add(1, std::memory_order_acq_rel);
    _host.store(0, std::memory_order_relaxed);
    _sample.store(0, std::memory_order_relaxed);
    _sequence.fetch_add(1, std::memory_order_release);
}
- (void)dealloc { [self stop]; }
@end

@implementation JarasMobileAudioInput {
    AudioUnit _unit;
    AVAudioPCMBuffer *_buffer;
    void (^_capture)(AVAudioPCMBuffer *, uint64_t);
    BOOL _running;
}
- (AVAudioFormat *)format { return _buffer.format; }
- (BOOL)running { return _running; }
- (void)setCapture:(void (^)(AVAudioPCMBuffer *, uint64_t))capture {
    // Caller stops the unit first: the realtime callback never loads a block
    // whose ownership is being changed by the control thread.
    _capture = [capture copy];
}
- (void)pause {
    if (_unit && _running) AudioOutputUnitStop(_unit);
    _running = NO;
}
- (OSStatus)captureFrames:(UInt32)frames time:(const AudioTimeStamp *)time flags:(AudioUnitRenderActionFlags *)flags {
    if (frames > _buffer.frameCapacity) return kAudioUnitErr_TooManyFramesToProcess;
    _buffer.frameLength = frames;
    const auto status = AudioUnitRender(_unit, flags, time, 1, frames, _buffer.mutableAudioBufferList);
    if (status == noErr && _capture) _capture(_buffer, time->mFlags & kAudioTimeStampHostTimeValid ? time->mHostTime : 0);
    return status;
}
static OSStatus mobileInputRender(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                                 UInt32 bus, UInt32 frames, AudioBufferList *data) {
    return [(__bridge JarasMobileAudioInput *)context captureFrames:frames time:time flags:flags];
}
- (BOOL)prepareWithSampleRate:(double)rate channels:(AVAudioChannelCount)channels error:(NSError **)error {
    if (_unit && _buffer.format.sampleRate == rate && _buffer.format.channelCount == channels) return YES;
    [self stop];
    OSStatus status = noErr;
#if TARGET_OS_IOS
    if (!std::isfinite(rate) || rate <= 0 || !channels || channels > 1024) status = kAudio_ParamError;
    if (status == noErr) {
        AudioComponentDescription description = {kAudioUnitType_Output, kAudioUnitSubType_RemoteIO, kAudioUnitManufacturer_Apple, 0, 0};
        status = AudioComponentInstanceNew(AudioComponentFindNext(NULL, &description), &_unit);
    }
    if (status == noErr) {
        UInt32 enabled = 1, disabled = 0;
        status = AudioUnitSetProperty(_unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enabled, sizeof(enabled));
        if (status == noErr) status = AudioUnitSetProperty(_unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disabled, sizeof(disabled));
    }
    if (status == noErr) {
        // Placa externa com mais de 2 entradas: o formato padrão só existe com um
        // layout de canais (sem ele vem nil e o buffer derrubava o app ao armar/monitorar).
        auto layout = [[AVAudioChannelLayout alloc] initWithLayoutTag:kAudioChannelLayoutTag_DiscreteInOrder | channels];
        AVAudioFormat *format = channels > 2
            ? [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channelLayout:layout]
            : [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:channels];
        _buffer = format ? [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:4096] : nil;
        if (!_buffer) status = kAudio_ParamError;
    }
    if (status == noErr) {
        auto format = _buffer.format;
        status = AudioUnitSetProperty(_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, format.streamDescription, sizeof(AudioStreamBasicDescription));
        if (status == noErr) status = jaras::configureDiscreteInputMap(_unit, channels);
        UInt32 maximum = 4096;
        if (status == noErr) status = AudioUnitSetProperty(_unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maximum, sizeof(maximum));
    }
    if (status == noErr) {
        AURenderCallbackStruct callback = {mobileInputRender, (__bridge void *)self};
        status = AudioUnitSetProperty(_unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 1, &callback, sizeof(callback));
    }
    if (status == noErr) status = AudioUnitInitialize(_unit);
#endif
    if (status == noErr) return YES;
    [self stop];
    if (error) *error = [NSError errorWithDomain:@"CatLive.MobileAudio" code:status userInfo:@{NSLocalizedDescriptionKey:@"No audio inputs available."}];
    return NO;
}
- (BOOL)startAndReturnError:(NSError **)error {
    if (_running) return YES;
    const auto status = _unit ? AudioOutputUnitStart(_unit) : kAudio_ParamError;
    if (status == noErr) { _running = YES; return YES; }
    if (error) *error = [NSError errorWithDomain:@"CatLive.MobileAudio" code:status userInfo:@{NSLocalizedDescriptionKey:@"No audio inputs available."}];
    return NO;
}
- (void)stop {
    if (_unit) {
        AudioOutputUnitStop(_unit);
        AudioUnitUninitialize(_unit);
        AudioComponentInstanceDispose(_unit);
        _unit = NULL;
    }
    _running = NO;
}
- (void)dealloc { [self stop]; }
@end
