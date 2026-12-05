#import <AVFoundation/AVFoundation.h>
NS_ASSUME_NONNULL_BEGIN
@interface JarasTimecodeGenerator : NSObject
@property(nonatomic,readonly) AVAudioSourceNode *node;
- (instancetype)initWithFormat:(AVAudioFormat *)format;
// Host time is the instant represented by position. end is in the same timebase.
- (void)configurePosition:(double)position end:(double)end hostTime:(uint64_t)hostTime rate:(double)fps mode:(NSString *)mode running:(BOOL)running destination:(int32_t)destination;
- (void)configurePosition:(double)position end:(double)end hostTime:(uint64_t)hostTime rate:(double)fps speed:(double)speed mode:(NSString *)mode running:(BOOL)running destination:(int32_t)destination;
- (void)setGain:(float)gain;
- (float)takePeak;
+ (NSArray<NSDictionary *> *)destinations;
@end
NS_ASSUME_NONNULL_END

NS_ASSUME_NONNULL_BEGIN
@interface JarasPreparedMetronomeProgram : NSObject
@end
@interface JarasMetronomeGenerator : NSObject
@property(nonatomic,readonly) AVAudioSourceNode *node;
- (instancetype)initWithFormat:(AVAudioFormat *)format;
- (void)setSections:(NSArray<NSDictionary *> *)sections soundA:(NSData *)soundA soundB:(NSData *)soundB mode:(NSInteger)mode;
+ (JarasPreparedMetronomeProgram *)prepareSections:(NSArray<NSDictionary *> *)sections soundA:(NSData *)soundA soundB:(NSData *)soundB mode:(NSInteger)mode;
- (void)applyPreparedSections:(JarasPreparedMetronomeProgram *)program;
- (void)setClickSections:(NSArray<NSDictionary*>*)sections sound:(NSData*)sound;
- (void)setGainA:(float)a gainB:(float)b;
- (void)setEnabled:(BOOL)enabled;
- (void)setCountInStart:(uint64_t)hostTime period:(double)period beats:(NSUInteger)beats;
// Execute a discontinuity on the audio clock, even if the UI delivers its next tick late.
- (void)scheduleJump:(double)position hostTime:(uint64_t)hostTime sampleTime:(double)sampleTime loopStart:(double)loopStart loopEnd:(double)loopEnd;
- (void)cancelJump;
- (void)configurePosition:(double)position hostTime:(uint64_t)hostTime running:(BOOL)running loopStart:(double)loopStart loopEnd:(double)loopEnd sampleTime:(double)sampleTime;
@end
NS_ASSUME_NONNULL_END

NS_ASSUME_NONNULL_BEGIN
@interface JarasProgramChangeSender : NSObject
- (void)setOutputMuted:(BOOL)muted;
- (void)setMarkers:(NSArray<NSDictionary*>*)markers destination:(int32_t)destination muted:(BOOL)muted;
- (void)setPosition:(double)position subPosition:(double)subPosition running:(BOOL)running subRunning:(BOOL)subRunning hostTime:(uint64_t)hostTime promotion:(uint64_t)promotion;
- (void)stop;
@end
NS_ASSUME_NONNULL_END

NS_ASSUME_NONNULL_BEGIN
@interface JarasTrackMIDISender : NSObject
- (void)setDestinationID:(int32_t)identifier channel:(int)channel;
- (void)setNotes:(NSArray<NSDictionary*>*)notes;
- (void)setHead:(int)head position:(double)position clock:(double)clock running:(BOOL)running loopStart:(double)start loopEnd:(double)end;
- (void)sendStatus:(uint8_t)status data1:(uint8_t)data1 data2:(uint8_t)data2;
- (void)releaseLive;
@end
NS_ASSUME_NONNULL_END
