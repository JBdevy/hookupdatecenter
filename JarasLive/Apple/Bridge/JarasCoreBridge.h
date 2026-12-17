#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@interface JarasCoreBridge : NSObject
+ (nullable NSData *)regionTempoPlan:(NSData *)metadata region:(NSString *)region target:(double)bpm clickBeats:(NSArray<NSNumber *> *)beats error:(NSError **)error NS_SWIFT_NAME(regionTempoPlan(_:region:target:clickBeats:));
+ (BOOL)renderFixedTempo:(NSURL *)input to:(NSURL *)output source:(NSArray<NSNumber *> *)source outputTimes:(NSArray<NSNumber *> *)outputTimes progress:(BOOL (^)(double))progress error:(NSError **)error NS_SWIFT_NAME(renderFixedTempo(_:to:source:outputTimes:progress:));
- (double)subplayPreparationPosition;
+ (void)setProjectSyncPaired:(BOOL)value;
- (nullable NSData *)projectSyncArrangementWithError:(NSError **)error NS_SWIFT_NAME(projectSyncArrangement());
- (nullable NSDictionary<NSString *,id> *)translateProjectSync:(NSData *)data arrangement:(NSData *)arrangement focus:(nullable NSString *)focus error:(NSError **)error NS_SWIFT_NAME(translateProjectSync(_:arrangement:focus:));
+ (void)setProjectSyncFollowing:(BOOL)following;
- (void)setProjectSyncID:(NSString *)identifier;
- (nullable NSData *)projectSyncFrameWithError:(NSError **)error NS_SWIFT_NAME(projectSyncFrame());
- (nullable NSData *)applyProjectSyncData:(NSData *)data elapsed:(double)elapsed first:(BOOL)first error:(NSError **)error NS_SWIFT_NAME(applyProjectSync(_:elapsed:first:));
- (BOOL)applyProjectEditData:(NSData *)data error:(NSError **)error;
- (BOOL)applyProjectMetadataEditData:(NSData *)data preservingWaveforms:(NSArray<NSString *> *)identifiers error:(NSError **)error NS_SWIFT_NAME(applyProjectMetadataEdit(_:preservingWaveforms:));
- (BOOL)applyTrackStructureEditData:(NSData *)data trackOrders:(NSDictionary<NSString *, NSArray<NSString *> *> *)orders preservingWaveforms:(NSDictionary<NSString *, NSString *> *)identifiers error:(NSError **)error NS_SWIFT_NAME(applyTrackStructureEdit(_:trackOrders:preservingWaveforms:));
- (BOOL)loadProjectData:(NSData *)data error:(NSError **)error NS_SWIFT_NAME(load(projectData:));
- (BOOL)loadProjectData:(NSData *)data waveforms:(NSDictionary<NSString *, NSArray<NSData *> *> *)waveforms error:(NSError **)error NS_SWIFT_NAME(load(projectData:waveforms:));
- (BOOL)executeAutomation:(NSString *)command target:(nullable NSString *)target value:(double)value error:(NSError **)error NS_SWIFT_NAME(executeAutomation(command:target:value:));
- (BOOL)executeCommand:(NSString *)command target:(nullable NSString *)target value:(double)value error:(NSError **)error NS_SWIFT_NAME(execute(command:target:value:));
- (nullable NSData *)snapshotWithError:(NSError **)error NS_SWIFT_NAME(snapshot());
- (nullable NSData *)metadataSnapshotWithError:(NSError **)error NS_SWIFT_NAME(metadataSnapshot());
- (nullable NSData *)trackMetadataSnapshotWithRevision:(uint64_t)revision error:(NSError **)error NS_SWIFT_NAME(trackMetadataSnapshot(previousRevision:));
- (nullable NSData *)playbackSnapshotWithError:(NSError **)error NS_SWIFT_NAME(playbackSnapshot());
- (BOOL)configureRegionSetlistData:(NSData *)data error:(NSError **)error;
- (BOOL)addTrackWithId:(NSString *)identifier name:(NSString *)name role:(NSString *)role error:(NSError **)error NS_SWIFT_NAME(addTrack(id:name:role:));
- (BOOL)resizeRegion:(NSString *)identifier start:(double)start end:(double)end error:(NSError **)error;
- (BOOL)moveRegion:(NSString *)identifier start:(double)start error:(NSError **)error;
- (BOOL)setFX:(NSString *)track data:(NSData *)data error:(NSError **)error;
- (BOOL)setClipFX:(NSString *)clip data:(NSData *)data error:(NSError **)error;
- (BOOL)setClipFXBypass:(NSString *)clip bypassed:(BOOL)bypassed error:(NSError **)error;
- (BOOL)setClipName:(NSString *)clip name:(NSString *)name error:(NSError **)error;
- (BOOL)setItemsMuted:(NSArray<NSString *> *)clips muted:(BOOL)muted error:(NSError **)error NS_SWIFT_NAME(setItemsMuted(_:muted:));
- (BOOL)setItemsGain:(NSArray<NSString *> *)clips gain:(double)gain error:(NSError **)error NS_SWIFT_NAME(setItemsGain(_:gain:));
- (BOOL)setClipText:(NSString *)clip text:(NSString *)text error:(NSError **)error;
- (BOOL)setTimecode:(NSString *)track data:(NSData *)data error:(NSError **)error;
- (BOOL)setMIDIInput:(NSString *)track slot:(int)slot error:(NSError **)error;
- (BOOL)setMIDIChannel:(NSString *)track channel:(int)channel error:(NSError **)error;
- (BOOL)setInputMonitoring:(NSString *)track enabled:(BOOL)enabled error:(NSError **)error;
- (BOOL)setRecordingMonitoring:(NSString *)track enabled:(BOOL)enabled error:(NSError **)error;
- (BOOL)setRecordingChannels:(NSString *)track channel:(int)channel error:(NSError **)error;
- (BOOL)setRecording:(NSString *)track first:(int)first count:(int)count format:(NSString *)format error:(NSError **)error;
- (BOOL)pasteItems:(NSData *)data song:(NSString *)song moving:(BOOL)moving error:(NSError **)error;
- (BOOL)insertAudioTracks:(NSData *)data song:(NSString *)song error:(NSError **)error;
- (BOOL)replaceAudioClip:(NSData *)data track:(NSString *)track error:(NSError **)error;
- (BOOL)addRecordedClip:(NSData *)data track:(NSString *)track error:(NSError **)error;
- (BOOL)setTrackHeights:(NSString *)song scales:(NSDictionary<NSString *, NSNumber *> *)scales error:(NSError **)error;
- (BOOL)setTrackHeight:(NSString *)song track:(NSString * _Nullable)track scale:(double)scale error:(NSError **)error;
- (BOOL)setTimelineLocks:(BOOL)locked options:(int)options error:(NSError**)error;
- (BOOL)editMasterColor:(unsigned int)color error:(NSError **)error;
- (nullable NSDictionary<NSString *, NSNumber *> *)randomizeTrackColors:(NSString *)song tracks:(NSArray<NSString *> *)tracks error:(NSError **)error NS_SWIFT_NAME(randomizeTrackColors(_:tracks:));
- (BOOL)setTrackMixerComponents:(NSString *)song masks:(NSDictionary<NSString *, NSNumber *> *)masks error:(NSError **)error;
- (BOOL)editTrack:(NSString *)identifier name:(NSString *)name color:(unsigned int)color error:(NSError **)error;
- (BOOL)renameTrack:(NSString *)identifier name:(NSString *)name error:(NSError **)error;
- (BOOL)soloTrackExclusively:(NSString *)identifier error:(NSError **)error;
- (BOOL)muteTrackExclusively:(NSString *)identifier error:(NSError **)error;
- (BOOL)setRegionInit:(NSString *)identifier count:(int)count bars:(BOOL)bars error:(NSError **)error;
- (BOOL)setRegionPitch:(NSString *)identifier semitones:(int)semitones tracks:(NSArray<NSString *> *)tracks groups:(NSArray<NSString *> *)groups error:(NSError **)error;
- (BOOL)editRegion:(NSString *)identifier name:(NSString *)name color:(unsigned int)color uppercaseName:(BOOL)uppercaseName error:(NSError **)error;
- (BOOL)setTimelineNames:(NSString *)song regions:(NSDictionary<NSString *,NSString *> *)regions markers:(NSDictionary<NSString *,NSString *> *)markers error:(NSError **)error;
- (BOOL)moveClip:(NSString *)clipId start:(double)start track:(NSString *)trackId error:(NSError **)error;
- (BOOL)deleteManualMarker:(NSString *)identifier error:(NSError **)error;
- (BOOL)setProjectTiming:(double)bpm beats:(int)beats unit:(int)unit settings:(NSData *)settings error:(NSError **)error;
- (BOOL)retimeTempoMarkers:(NSData *)data error:(NSError **)error;
- (BOOL)setTempoMarkers:(NSData *)data error:(NSError **)error;
- (BOOL)setTempoMarkers:(NSData *)data removing:(NSArray<NSString *> *)identifiers error:(NSError **)error;
- (BOOL)setTempoMarker:(NSString *)identifier position:(double)position bpm:(double)bpm beats:(int)beats unit:(int)unit timebase:(NSString *)timebase error:(NSError **)error;
- (BOOL)setTempoMarker:(NSString *)identifier position:(double)position bpm:(double)bpm beats:(int)beats unit:(int)unit timebase:(NSString *)timebase curve:(NSString *)curve error:(NSError **)error;
- (BOOL)setSectionMarker:(NSString *)identifier name:(NSString *)name position:(double)position color:(unsigned int)color loop:(BOOL)loop error:(NSError **)error;
- (BOOL)setMarker:(NSString *)identifier name:(NSString *)name position:(double)position color:(unsigned int)color error:(NSError **)error;
- (BOOL)regionsFromClips:(NSArray<NSString *> *)clips identifiers:(NSArray<NSString *> *)identifiers error:(NSError **)error;
- (BOOL)regionFromClip:(NSString *)clipId identifier:(NSString *)identifier error:(NSError **)error;
- (BOOL)setTrackRouting:(NSData *)data error:(NSError **)error;
- (BOOL)setOutputPatches:(NSString *)track data:(NSData *)data error:(NSError **)error;
- (BOOL)setOutputPatch:(NSString *)track first:(int)first count:(int)count slot:(int)slot error:(NSError **)error;
- (BOOL)groupTracks:(NSArray<NSString *> *)identifiers error:(NSError **)error;
- (BOOL)reorderTrack:(NSString *)track before:(NSString *)before error:(NSError **)error;
- (void)advance:(double)elapsed;
- (void)finishCurrentSong:(BOOL)enabled;
- (NSString *)classifyFilename:(NSString *)filename;
@end
/// Engraves MIDI notes as a printable score (PDF). Each note is a dictionary
/// with "start" and "length" in quarter notes and "pitch" (MIDI number).
@interface JarasSheetMusic : NSObject
+ (nullable NSData *)pdfWithNotes:(NSArray<NSDictionary<NSString *, NSNumber *> *> *)notes title:(NSString *)title
                            tempo:(double)tempo numerator:(int)numerator denominator:(int)denominator;
@end
@interface JarasMeterBank : NSObject
- (void)recordPeak:(float)value slot:(NSUInteger)slot;
- (float)takePeak:(NSUInteger)slot;
@end
NS_ASSUME_NONNULL_END
