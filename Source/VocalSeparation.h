#import <Foundation/Foundation.h>
#import <CoreML/CoreML.h>
#import "YTMUMDXSeparator.h"

typedef NS_ENUM(NSInteger, YTMUVocalSeparationMode) {
    YTMUVocalSeparationModeVocalOnly = 0,
    YTMUVocalSeparationModeNormal = 1,
    YTMUVocalSeparationModeBackgroundOnly = 2,
};

@interface YTMUVocalSeparationManager : NSObject
@property (atomic, strong, readonly) MLModel *coreMLModel;
@property (atomic, strong, readonly) YTMUMDXSeparator *separator;
@property (atomic, assign, readonly) BOOL isModelReady;
@property (atomic, assign, readonly) BOOL isModelLoading;
@property (atomic, strong, readonly) NSError *modelLoadError;
@property (atomic, assign) float vocalVolume;
@property (atomic, assign) float backgroundVolume;
@property (atomic, assign, readonly) BOOL isSingEnabled;
@property (nonatomic, assign) YTMUVocalSeparationMode selectedMode;

+ (instancetype)sharedInstance;
- (NSString *)modelPackagePath;
- (BOOL)hasModelOnDisk;
- (void)loadModelIfAvailableWithCompletion:(void (^)(BOOL ready, NSError *error))completion;
@end

// Accessed on the main thread. Preparation alone never selects a stem.
NSString *YTMUSingPreparedAudio(NSString *videoID);
void YTMUSingPlaybackTick(void);
NSString *YTMUSongAudioURL(NSString *videoID);
void YTMUSingDebugPlay(void);
void YTMUSingPrepareExport(NSString *vid, NSURL *input, void (^completion)(BOOL));
BOOL YTMUSingWriteInstrumental(NSURL *input, NSURL *output, YTMUMDXSeparator *separator, double expectedDuration, NSError **error);
// Server processing (old phones): upload the downloaded song, poll the job,
// and stream the finished stems back. Implemented in MusicHaptics.x.
BOOL YTMUSingServerModeEnabled(void);
BOOL YTMUMusicHapticsServerModeEnabled(void);
NSString *YTMUSingServerStemURL(NSString *videoID, NSInteger mode);
NSString *YTMUSingServerHapticsURL(NSString *videoID);
void YTMUSingServerPrepare(void (^progress)(NSString *state), void (^completion)(BOOL ready, NSString *detail));
// Live server-prepare state for whichever surface asks (settings row, mic
// badge): idle / uploading:NN / queued / processing:NN / downloading /
// ready / failed / disabled / need_song / need_pairing / timeout. The
// state belongs to YTMUSingServerStateVideoID; a different song reads idle
// (or ready when both stems are already cached on-device).
NSString *YTMUSingServerState(void);
NSString *YTMUSingServerStateVideoID(void);
BOOL YTMUSingServerBusy(void);
BOOL YTMUSingServerStemsCached(NSString *videoID);
// Server stem transport (VocalPlayerProbe.x): while a server stem owns
// playback the original player is paused by us, so play/pause must drive
// the stem instead. Returns YES when it handled the press.
BOOL YTMUSingServerTogglePause(BOOL wantPause);
BOOL YTMUSingServerStemActive(void);
// Render tap stand-down (SingRenderTap.x): server mode must not also run
// the local delay line + MDX worker. Set from the main thread.
void YTMUSingRenderSetServerStandDown(BOOL standDown);
