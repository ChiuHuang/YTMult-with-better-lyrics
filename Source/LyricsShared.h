#ifndef LyricsShared_h
#define LyricsShared_h

#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <MediaPlayer/MediaPlayer.h>
#import <objc/runtime.h>
#import "YTMUTurnstileManager.h"
#import "Headers/YTPlayerViewController.h"
#import "Headers/YTIButtonRenderer.h"
#import "Headers/YTMNowPlayingViewController.h"
#import "Headers/ELMNodeController.h"
#import "Headers/YTMActionRowView.h"

#ifndef TWEAK_GIT_COMMIT
#define TWEAK_GIT_COMMIT "unknown"
#endif

@interface UIView ()
- (UIViewController *)_viewControllerForAncestor;
@end

@interface ELMTouchCommandPropertiesHandler : NSObject
- (void)handleTap;
@end

@interface YTIButtonRenderer ()
- (BOOL)isDisabled;
@end

@interface YTMNowPlayingViewController (YTMULyrics)
- (void)ytmu_makeLyricsViewClickable:(UIView *)v;
- (void)ytmu_didTapLyricsBar:(UITapGestureRecognizer *)gesture;
- (BOOL)ytmu_replaceLyricsChip:(UIView *)official;
@end

@interface YTPlayerViewController (YTMUExt)
- (double)currentMediaTime;
- (void)seekToTime:(double)time toleranceBefore:(double)before toleranceAfter:(double)after;
// %new helpers from SponsorBlock.x: Logos does not make them visible to the
// type checker inside the hook body, so the call sites need the declaration.
- (double)ytmu_introEndInSegments:(NSArray *)segments;
- (void)ytmu_applyLyricsOffsetForVideoID:(NSString *)videoID offset:(double)offset reason:(NSString *)reason;
@end

@interface YTFormattedStringLabel : UILabel
@end

@interface YTMLightweightMusicDescriptionShelfCell : UIView
@property (retain, nonatomic) UITextView *lyrics;
@end

@interface YTMULyricsCell : UITableViewCell
@property (nonatomic, strong) UILabel *lyricLabel;
@property (nonatomic, strong) UILabel *transLabel;
@property (nonatomic, strong) UILabel *wipeLabel;
@property (nonatomic, strong) CAShapeLayer *wipeMask;
// The moving alpha edge inside that mask, held rather than looked up: the tick
// runs 120 times a second per active row and there is exactly one of these.
@property (nonatomic, strong) CAGradientLayer *wipeFeather;
// 0 = the feather's axes run left to right, 1 = right to left. Recorded so the
// tick only rewrites them when a cell's layout direction actually differs from
// what they were set to in the init.
@property (nonatomic, assign) NSInteger wipeFeatherRTL;
@property (nonatomic, assign) CGFloat wipeProgress;
@property (nonatomic, copy) NSString *cachedWordLayoutKey;
@property (nonatomic, strong) NSArray *cachedWordRects;
// The continuous sweep (spoti.pw's karaoke fill), built with the layout cache:
// per visual row of the wrapped line, the row's union rect and the row's knot
// list -- one packed {ms, x, slope} anchor per word plus the row's end anchor,
// Fritsch-Carlson slopes so the cursor never runs backwards. Parallel arrays,
// index-aligned; a row whose knot list is empty contributes no sweep.
@property (nonatomic, strong) NSArray *cachedSweepRowRects;   // NSValue CGRect
@property (nonatomic, strong) NSArray *cachedSweepRowKnots;   // NSArray of NSValue-packed anchors
@property (nonatomic, copy) NSString *lastColorKey;
// Playback time of the last mask write, so the tick can floor how often the
// wipe geometry is rebuilt (YTMUMaskWriteFloorMs) without quantizing the word
// fraction, which is what used to make the wipe step.
@property (nonatomic, assign) double lastMaskWriteMs;
// How bright this row is by its distance from the sung line. 1 for the sung
// line itself, 0.0 five lines out. A multiplier on top of the inactive ink, so
// the existing colour maths is untouched.
@property (nonatomic, assign) CGFloat distanceAlpha;
@property (nonatomic, assign) NSInteger lastHapticPartIndex;
// Horizontal alignment for this row, decided by the per-line voice: the lead
// stays natural, a second singer goes right, a group sits centred.
@property (nonatomic, assign) NSTextAlignment ytmu_textAlign;
// The other duet display mode (pref `lyricsDuetDisplay`): a small caps marker
// printed ABOVE the lyric line and only where the singer changes, instead of
// moving the line. Same per-line `singer` / `duet` keys, so the two modes never
// both draw. Nil text means no marker, and the label's height constraint goes to
// zero with it, so a solo track lays out exactly as it did before duet support.
@property (nonatomic, strong) UILabel *singerLabel;

// The background voice / stage direction a line carries (`bg` in the payload,
// from TTML ttm:role="x-bg" or an LRC [bg:] group). Its OWN line under the
// lyric, dimmed, never translated -- folding it into the lyric text is what
// made it sing along with the lead. Pinned to zero height when the line has
// none, so a track with no background voice lays out byte-identically to one
// without this.
@property (nonatomic, strong) UILabel *bgLabel;
// The cue's OWN word-by-word timeline. The payload already carries the cue's
// `parts` with their own timings (6 of the 8 cue rows on Cubism do), and until
// this existed the device threw them away and printed the cue as static text --
// so the backing vocal lit up in step with the LEAD's wipe instead of its own.
// Same shape as the vocal pair: a full copy of the text, dim, under a mask that
// grows across it.
@property (nonatomic, strong) UILabel *bgWipeLabel;
@property (nonatomic, strong) CAShapeLayer *bgWipeMask;
// The cue sub-dict as it arrived, kept for the tick. Nil is the normal case.
@property (nonatomic, strong) NSDictionary *cueLyric;
// The row this cue belongs to, so its layout cache cannot outlive the line whose
// index produced it (cells are recycled across rows).
@property (nonatomic, assign) NSInteger cueRowIndex;
@property (nonatomic, copy) NSString *cachedCueLayoutKey;
@property (nonatomic, strong) NSArray *cachedCueRects;

// Romanization / transliteration for the row (`romanization`, from TTML
// x-roman or a <transliterations> block). Same placement and same collapse rule
// as bgLabel: it is a reading OF the line, not another line.
@property (nonatomic, strong) UILabel *romanLabel;

// The instrumental-gap ribbon (braccato's instrumental-wave style). A bezier
// wave that oscillates between two shapes and flattens across the gap, built
// in -layoutSubviews because the width is not known until then.
@property (nonatomic, strong) CAShapeLayer *waveLayer;
@property (nonatomic, assign) BOOL waveActive;
// 0 at the start of the gap, 1 at its end; drives the flatten.
@property (nonatomic, assign) CGFloat waveProgress;
@property (nonatomic, assign) CGFloat waveWidth;
// Break dots for LONG instrumental gaps (the reference's kBreakMinMs): the
// wave ribbon covers a gap from five seconds up; at seven or more the row
// renders three circles instead -- wait, fade in, breathe, fill in the next
// line's reading order, then swell and collapse before the line returns. The
// timeline is evaluated procedurally from the media clock
// (-ytmu_tickBreakDotsAtMs:) rather than baked into CAKeyframeAnimations on a
// layer clock, because the tick already visits the active row every frame and
// a frozen player clock then holds the dots by itself.
@property (nonatomic, strong) NSArray *breakDots;      // the 3 circle layers, created lazily
@property (nonatomic, assign) BOOL breakDotsActive;
@property (nonatomic, assign) BOOL breakDotsReversed;  // fill right-to-left (RTL line after the break)
@property (nonatomic, assign) double breakDotsStartMs;
@property (nonatomic, assign) double breakDotsLenMs;
// Typewriter reveal mask (Source/LyricsStream.x drives it). The label keeps
// its FULL text the whole time, so the row height never changes mid-reveal.
@property (nonatomic, strong) CAGradientLayer *typeMask;
- (void)setWipeProgress:(CGFloat)progress;
- (void)clearWipe;
// Take (or drop) the long-break dots. Everything the tick needs is handed in
// here: the timeline's domain, the fill order and the resolved ink colour.
// Safe on every configure, including on a recycled cell.
- (void)ytmu_setBreakDotsActive:(BOOL)on startMs:(double)startMs lenMs:(double)lenMs
                       reversed:(BOOL)reversed color:(UIColor *)color;
// Advance the dots to `nowMs` (the song clock, ms). No-op on rows without
// active dots.
- (void)ytmu_tickBreakDotsAtMs:(double)nowMs;
// Cross-fade the revealed layer to `alpha` over `duration`. Replaces both
// halves of the arrival/departure fade so a reconfigure or a recycle can drop a
// half-finished one through -clearWipe.
- (void)ytmu_fadeHighlightTo:(CGFloat)alpha duration:(NSTimeInterval)duration;
// Mask that reveals the WHOLE label, used by a line-synced row whose active
// colour now lives on the reveal layer instead of the base one.
- (void)ytmu_showFullWipe;
// The arrival: primes the reveal layer to nothing and fades it up, unless a
// fade is already in flight (then it retargets from what is on screen).
- (void)ytmu_beginHighlightArrivalWithDuration:(NSTimeInterval)duration;
- (void)ytmu_setDistanceAlpha:(CGFloat)alpha;
// Show or clear this row's voice marker; nil is the normal case and is safe to
// call on every configure, including on a recycled cell.
- (void)ytmu_setSingerMarker:(NSString *)text;
// The background cue (`bg`) and the romanization (`romanization`) for this row.
// Either may be nil, and nil is the normal case; both must be safe on every
// configure because cells are recycled.
- (void)ytmu_setSubRowsWithBg:(NSString *)bgText roman:(NSString *)romanText;
// Hand this row its cue sub-dict (`lyric[@"bg"]`) so the tick can run the cue's
// own word timings, or nil on every configure that has none. Cells are recycled,
// so this is called from -configureCell like everything else per-row.
- (void)ytmu_setCueLyric:(NSDictionary *)cue row:(NSInteger)row;
@end

// (Typewriter) category for the cell -- see the note on the view controller's
// copy below. fraction 0 hides the text, 1 shows all of it.
@interface YTMULyricsCell (Typewriter)
- (void)ytmu_setTypeFraction:(CGFloat)fraction;
- (void)ytmu_clearType;
@end

// The surface a lyrics cell talks back to. Two conformers: the legacy
// YTMULyricsViewController (modal sheet / embedded panel / landscape
// fullscreen) and YTMUMergedLyricsView, the merged portrait page, which
// is a plain UIView inside the player surface -- no view controller is
// created or hosted for the new UI. The cell's word-tap seek resolves
// its owner through this protocol (nearest conforming superview first,
// then a conforming ancestor controller) instead of casting
// _viewControllerForAncestor, which in the merged page is the watch
// controller and does not answer any of these selectors.
@protocol YTMULyricsSurface <NSObject>
@property (nonatomic, strong) NSArray *lyrics;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, assign) BOOL isSynced;
@property (nonatomic, assign) double clockRawTime;
@property (nonatomic, assign) NSTimeInterval clockRawWall;
- (NSString *)wbwDisplayTextForLyric:(NSDictionary *)lyric ranges:(NSArray **)outRanges;
@end

@interface YTMULyricsViewController : UIViewController <UITableViewDelegate, UITableViewDataSource, YTMULyricsSurface>
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) NSArray *lyrics;
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, assign) NSInteger currentIndex;
@property (nonatomic, strong) NSIndexSet *activeIndexes;
// The last row that ever entered the active set this song. The distance
// ladder anchors on it when the active set is EMPTY (an inter-line gap):
// anchoring on -1 there made labs(row - (-1)) push every row four or more
// past the finished line to alpha 0 -- the lines vanished between lines.
@property (nonatomic, assign) NSInteger ytmuLastSungRow;
@property (nonatomic, assign) BOOL isLoading;
@property (nonatomic, copy) NSString *loadingVideoID;
@property (nonatomic, strong) UIImageView *artworkImageView;
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIView *darkOverlay;
@property (nonatomic, assign) BOOL isModal;
@property (nonatomic, assign) BOOL isSynced;
@property (nonatomic, strong) NSString *lastColorKey;
@property (nonatomic, copy) NSString *cachedWordLayoutKey;
@property (nonatomic, strong) NSArray *cachedWordRects;
@property (nonatomic, strong) NSDate *loadingSince;
@property (nonatomic, copy) NSString *artworkVideoID;
@property (nonatomic, copy) NSString *displayedVideoID;
@property (nonatomic, strong) UIView *songTintView;
@property (nonatomic, strong) UILabel *fpsLabel;
@property (nonatomic, strong) UIButton *offsetButton;
@property (nonatomic, assign) NSInteger suppressWordSeekRow;
@property (nonatomic, strong) UIView *landscapeArtPanel;
@property (nonatomic, strong) UIImageView *landscapeArtImageView;
@property (nonatomic, strong) UIView *landscapeRightPanel;
@property (nonatomic, strong) UIView *landscapeInfoPanel;
@property (nonatomic, strong) UILabel *landscapeTitleLabel;
@property (nonatomic, strong) UILabel *landscapeArtistLabel;
@property (nonatomic, strong) UIView *landscapeProgressTrack;
@property (nonatomic, strong) UIView *landscapeProgressFill;
@property (nonatomic, strong) UIView *landscapeProgressKnob;
@property (nonatomic, strong) UILabel *landscapeElapsedLabel;
@property (nonatomic, strong) UILabel *landscapeTotalLabel;
@property (nonatomic, strong) UIButton *landscapeExitButton;
@property (nonatomic, strong) UIButton *landscapePrevButton;
@property (nonatomic, strong) UIButton *landscapePlayButton;
@property (nonatomic, strong) UIButton *landscapeNextButton;
@property (nonatomic, strong) UIView *landscapeToolbar;
@property (nonatomic, strong) UIButton *landscapeProviderButton;
@property (nonatomic, strong) UIButton *landscapeReloadButton;
@property (nonatomic, strong) UIButton *headerMenuButton;
@property (nonatomic, strong) UIButton *tapticStreamButton;
@property (nonatomic, strong) UIButton *singStreamButton;
@property (nonatomic, strong) UIButton *landscapeTapticButton;
@property (nonatomic, strong) UIButton *landscapeSingButton;
@property (nonatomic, strong) MPVolumeView *mergedVolumeView;
@property (nonatomic, strong) UIButton *mergedQueueButton;
@property (nonatomic, strong) UIButton *mergedLyricButton;
@property (nonatomic, strong) UIButton *mergedSingButton;
@property (nonatomic, copy) NSString *providerJobID;
@property (nonatomic, copy) NSString *providerProbeVideoID;
@property (nonatomic, strong) NSTimer *providerPollTimer;
@property (nonatomic, strong) NSArray *providerCandidates;
@property (nonatomic, assign) NSInteger providerIndex;
@property (nonatomic, strong) UILabel *providerSwitcherLabel;
@property (nonatomic, strong) UIButton *providerPrevButton;
@property (nonatomic, strong) UIButton *providerNextButton;
@property (nonatomic, copy) NSString *lastProvider;
@property (nonatomic, copy) NSString *lastSongTitle;
@property (nonatomic, copy) NSString *lastSongArtist;
@property (nonatomic, copy) NSString *songMetaVideoID;
@property (nonatomic, copy) NSString *providerMetaVideoID;
@property (nonatomic, copy) NSString *providerDataVideoID;
@property (nonatomic, assign) double clockRawTime;
@property (nonatomic, assign) NSTimeInterval clockRawWall;
@property (nonatomic, assign) BOOL landscapeIsPlaying;
@property (nonatomic, assign) NSInteger fpsTicks;
@property (nonatomic, assign) NSTimeInterval fpsWindowStart;
// The tick's own main-thread cost, so `[FPS]` can say WHY a rate is low instead
// of only what it is. See -updatePlaybackTime.
@property (nonatomic, assign) NSTimeInterval fpsLastTickAt;
// When the body of -updatePlaybackTime started, so its cost can be measured at
// the end. The frame GAP is a different number (fpsGapLastAt) and the two must
// not be confused: a steady 60Hz link has a 16.66ms gap and a near-zero body.
@property (nonatomic, assign) NSTimeInterval fpsBodyStart;
@property (nonatomic, assign) NSTimeInterval fpsGapLastAt;
// The per-line [start, end) windows, precomputed. `timingTable` is n pairs of
// doubles: the first n are the starts, the next n the ends, and an end <= start
// marks a line that can never be active. Rebuilt by -ytmu_rebuildTimingTable when
// the payload changes, because deriving an end time walks the line's word parts
// and doing that per line per tick cost the frame rate.
@property (nonatomic, strong) NSMutableData *timingTable;
@property (nonatomic, assign) NSUInteger timingCount;
// The row width the current lyric size was fitted for. The fit is measured, so it
// has to be redone when the row changes width (a rotation) and NOT on every
// layout pass -- this is what tells the two apart.
@property (nonatomic, assign) CGFloat fittedRowWidth;
// Set when the reader scrolls the lyrics by hand. Auto-focus (following the sung
// line) stays off until they tap. The guard used to be isDragging, which is true
// for the length of a flick and false the moment it ends -- so the next line
// change pulled them back to the song.
@property (nonatomic, assign) BOOL userScrolledLyrics;
@property (nonatomic, assign) double fpsTickMsTotal;
@property (nonatomic, assign) double fpsTickMsMax;
@property (nonatomic, assign) NSInteger fpsTickSamples;
@property (nonatomic, assign) float lastVolume;
// --- Streaming translation (Source/LyricsStream.x) ---
@property (nonatomic, strong) id tstreamClient;
@property (nonatomic, copy) NSString *tstreamVideoID;
@property (nonatomic, assign) BOOL tstreamGotLyrics;
@property (nonatomic, assign) BOOL tstreamGotFinal;
// Latched when the stream failed and the blocking fetch took over: without it
// a deterministic failure (400 from a bad lang, a dead endpoint) would re-enter
// the stream path forever.
@property (nonatomic, assign) BOOL tstreamFallbackUsed;
// The in-flight `probe=1` reconciliation (the old /api/lyrics/check). Held in a
// property because the client's -init resumes the task and nothing else retains
// it; a probe that lands after the reader left the song is dropped by the
// still-current check inside its handler, not by this being nil.
@property (nonatomic, strong) id probeClient;
// --- Typewriter reveal state, keyed by lyric row ---
@property (nonatomic, strong) NSMutableDictionary *typeState;
@property (nonatomic, strong) NSMutableSet *typeRows;
@property (nonatomic, assign) NSTimeInterval typeLastWall;
// NO until something proves the translation is being produced live, so a
// cached payload paints whole. Armed by the stream on `lyrics stage=raw` (a
// live fetch is about to stream) and by a blocking response the server tagged
// cached:0; cleared on every song change. Read by ytmu_typeStep AND by
// ytmu_typeRow:activate: -- the latter is the one that would otherwise install
// a zero-fraction mask on a cache hit and blank the line outright.
@property (nonatomic, assign) BOOL typewriterLive;
- (void)updateLyrics:(NSArray *)newLyrics;
- (void)fetchLyricsForVideo:(NSString *)videoID;
- (void)loadArtworkForVideo:(NSString *)videoID;
- (void)forceReloadLyrics;
- (void)dismissModal;
- (NSString *)wbwDisplayTextForLyric:(NSDictionary *)lyric ranges:(NSArray **)outRanges;
// Implemented in Source/LyricsSheet.x, but CALLED from Source/LyricsStream.x, so
// they are declared here rather than in that file's own category. A declaration
// in LyricsStream.x's @interface would demand a definition in the
// @implementation of the same category in the same file, and fail with
// -Werror,-Wincomplete-implementation. A declaration here is satisfied by the
// primary @implementation in LyricsSheet.x.
- (BOOL)ytmuIsInstrumentalLyric:(NSDictionary *)lyric;
- (void)ytmu_applyProviderMeta:(NSDictionary *)dict forVideoID:(NSString *)videoID;
- (void)ytmu_updateLandscapeMetadata;
// Declared here as well as in LyricsSheet.x because LyricsStream.x CALLS it and
// Logos does not share the category interface across translation units: without
// it the stream's own upgrade branch is an unknown selector at compile time,
// which is the same trap as the VC's methods below.
- (void)ytmu_startFullFetchForVideoID:(NSString *)videoID force:(BOOL)force from:(NSString *)from;
- (void)fetchFullLyricsForVideo:(NSString *)videoID jwt:(NSString *)jwt force:(BOOL)force;
@end

// The five methods below are implemented in Source/LyricsStream.x as
// @implementation YTMULyricsViewController (Typewriter) -- the matching
// YTMULyricsCell (Typewriter) pair is above. They must NOT be declared in the
// primary @interface: a primary declaration obliges EVERY @implementation of
// that class to define the method, and a definition in a category in another
// file does not satisfy it, so LyricsSheet.x fails with
// -Werror,-Wincomplete-implementation. A category declaration carries no such
// requirement, which is why LyricsStream.x forward-declares them the same way.
//
// The PROPERTIES stay in the primary @interface on purpose: clang
// auto-synthesizes their accessors and ivars in LyricsSheet.x, and a property
// declared in a category gets no synthesis at all.
@interface YTMULyricsViewController (Typewriter)
- (void)ytmu_openTranslateStream:(NSString *)videoID jwt:(NSString *)jwt force:(BOOL)force;
// probe=1 reconciliation. Implemented in LyricsStream.x, not LyricsSheet.x:
// YTMULyricsSSEClient is defined there and Logos does not share classes across
// translation units.
- (void)ytmu_probeServerTierForVideoID:(NSString *)videoID;
- (void)ytmu_cancelTranslateStream;
- (void)ytmu_typeRow:(NSInteger)row activate:(BOOL)activate;
- (void)ytmu_typeResetAll;
- (void)ytmu_typeStep;
@end

@interface YTPlayerViewController (YTMU_Lyrics)
- (CGFloat)currentVideoMediaTime;
@end

@interface YTMNowPlayingViewController (YTMU_Lyrics)
- (void)ytmu_keepLyricsButtonActive;
- (void)ytmu_makeLyricsViewClickable:(UIView *)v;
- (void)ytmu_didTapLyricsButtonAction:(id)sender;
- (void)ytmu_didTapLyricsBar:(UITapGestureRecognizer *)gesture;
@end

extern double g_currentPlaybackTime;
extern NSString *g_currentVideoID;
extern __weak YTPlayerViewController *g_activePlayer;
extern __weak UIViewController *g_activeNowPlayingVC;
extern NSMutableDictionary *g_lyricsCache;
extern NSString *g_globalLoadingVideoID;
extern BOOL g_globalLoadingInFlight;
extern NSDate *g_loadingSince;
extern __weak id g_activeEngagementPanelContainer;

// Everything below is defined in the .x (C) translation units. A .xm file
// (Logos compiles it as C++) that includes this header would otherwise
// reference them with C++ linkage and fail at link time with
// `Undefined symbols ... declaration possibly missing 'extern "C"'`.
#ifdef __cplusplus
extern "C" {
#endif

// Defined in LyricsEngagement.x: marks the lyrics chip (and everything inside
// it) on `ytmu_isLyricsButton`, re-enables the controls in it, and returns it.
UIView *YTMUMarkLyricsPath(UIView *leaf);
void YTMUReleaseGlobalFetch(void);
// Device-side RAM store for every provider's lyrics (never persisted).
void YTMUProviderLyricsStore(NSString *videoID, NSArray *entries);
NSArray *YTMUProviderLyricsForProvider(NSString *videoID, NSString *provider);
NSUInteger YTMUProviderLyricsCount(NSString *videoID);
NSArray *YTMUProviderNamesForVideo(NSString *videoID);
void YTMUProviderLyricsDrop(NSString *videoID);
BOOL YTMULyricsPreference(NSString *key, BOOL fallback);
// Frame rate our per-frame work runs at (60/120; default 120). Read live, so
// flipping the settings row applies wherever the caller re-applies its
// CADisplayLink's preferredFrameRateRange on the settings notification.
NSInteger YTMUAnimFrameRate(void);
double YTMULyricsOffsetForVideoID(NSString *videoID);
void YTMULyricsSetOffsetForVideoID(NSString *videoID, double offset);
double YTMULyricsManualOffsetForVideoID(NSString *videoID);
double YTMULyricsSponsorOffsetForVideoID(NSString *videoID);
void YTMULyricsSetSponsorOffsetForVideoID(NSString *videoID, double offset);
NSString *YTMUApiBase(void);
NSString *YTMUTargetLang(void);
NSString *YTMUUrlEncode(NSString *s);
NSString *YTMUAutoZhParam(void);
NSString *YTMULyricsTier(NSArray *lyrics);
void sendDebugLog(NSString *msg);
void sendDebugLogWithPayload(NSString *event, NSString *msg, NSDictionary *payload);
BOOL YTMUDebugUploadAllowed(NSString *level);
// Debug device mode (Source/DebugDeviceMode.x): an OTP pairs THIS device with
// the server, and only a paired device may upload the request capture.
BOOL YTMUDebugDeviceEnabled(void);
void YTMUDebugDeviceSetEnabled(BOOL on);
void YTMUDebugDeviceForget(void);
NSDictionary *YTMUDebugDeviceStatus(void);
void YTMUDebugDeviceEnroll(NSString *otp, void (^done)(BOOL ok, NSString *message));
// Transport observation. Source/Downloading.x owns the ONE hook pair on
// NSURLSession / AVURLAsset and hands every request to both consumers: the
// audio-stream capture below (what the download badge copies) and the debug
// device buffer (which only stores anything once a device is paired).
void YTMUDownloadCaptureStreamURL(NSURL *url);
// Exported read of the captured audio stream store (cleaned of range/rn/sq),
// vid-keyed with the newest-seen URL as fallback. Taptic Speaker live mode.
NSString *YTMUCapturedAudioStreamURL(NSString *videoID);
void YTMUDebugDeviceNoteRequest(NSURL *url, NSString *method, NSData *httpBody);
// A runtime probe of the player/watch/now-playing classes (Source/Downloading.x
// builds the payload on a badge tap whose capture came up empty; the media
// stack never crosses NSURLSession, so the next hook target must come from
// the device itself). Same paired-device token as the traffic capture.
void YTMUDebugDeviceNoteProbe(NSString *label, NSString *vid, NSDictionary *payload);
// Re-run the focused player census (player-census2) by hand. The automatic pass
// is dispatch_once per PROCESS, so a device paired after its first play would
// never send one; the Debug page's manual row calls this instead.
void YTMURunPlayerCensus2Manually(void);
// Application log lines (Source/DebugLogCapture.x hooks NSLog and _os_log_impl).
// `src` is "nslog" (fully formatted) or "oslog" (the raw FORMAT STRING -- the
// argument buffer is not decoded, so %@/%d are still in it). Same paired-device
// token, budgeted per flush window so a chatty app cannot crowd out the traffic
// records.
void YTMUDebugDeviceNoteLog(NSString *src, NSString *line);
// The enrolled pairing token itself (DebugDeviceMode.x). The server keeps only
// its hash, so this is the one place the credential for GET /api/debug/fetch
// (X-YTMU-Debug-Token header) can be copied from.
NSString *YTMUDebugDeviceToken(void);
// Runs the screenshot-triggered UI dump on demand (dashboard-requested
// via the debug command poll in DebugDeviceMode.x).
void YTMUDebugRequestUIDump(void);
// Opens the vendored FLEX explorer (Source/FLEXBridge.x). Debug page
// row + status-bar long-press (token-gated) are the only entries.
void YTMUDebugShowFLEX(void);
// Downloaded files (Source/FFMpegDownloader.m records on success,
// Source/Downloading.x reads to feed the file back to the player).
void YTMURememberDownload(NSString *videoID, NSString *mediaName);
NSString *YTMULocalAudioPathForVideoID(NSString *videoID);
// The downloaded file's base name ("<author> - <title>") for a video id, even
// when the file is gone. Offline the player response is nil, so this is the only
// song identity the device still has.
NSString *YTMULocalMediaNameForVideoID(NSString *videoID);
// The Downloads page lists files, the app's player takes ids: this is the
// reverse of the vid -> mediaName map, and the entry point that asks the app
// to play one (NO when this build offers no way in, so the caller can fall
// back rather than swallow the tap).
NSString *YTMUVideoIDForMediaName(NSString *mediaName);
BOOL YTMUPlayVideoID(NSString *videoID);
// Reachability of the lyrics API host: the app's own player cannot START
// offline (its metadata fetch is the network round trip the local-file swap
// sits behind), so a download tap that lands offline must skip straight to
// the local AVPlayer path -- which needs no network at all.
BOOL YTMUIsNetworkReachable(void);
// One-shot sweep: audio files under ANY YTMusicUltimate folder outside the
// canonical Documents/YTMusicUltimate get MOVED there (container changes after
// a tweak update leave them strayed). Call sites: the Downloads page reload
// and the playback lookup's first miss.
void YTMUAdoptStrayedDownloads(void);
BOOL YTMUAppSettingBool(NSString *key, BOOL dflt);
NSString *YTMULyricsCacheDirectory(void);
NSString *YTMULyricsCachePathForVideoID(NSString *vid);
BOOL YTMULyricsCacheEnabled(void);
NSInteger YTMULyricsCacheMaxCount(void);
NSInteger YTMULyricsCacheMaxSizeMB(void);
NSInteger YTMULyricsCacheFormatVersion(void);
NSInteger YTMULyricsCacheVersionForVideoID(NSString *videoID);
void YTMULyricsCacheSave(NSString *videoID, NSArray *lyrics);
BOOL YTMULyricsIsUsable(NSArray *lyrics, NSDictionary *dict);
NSArray *YTMULyricsCacheLoad(NSString *videoID);
NSDictionary *YTMULyricsCacheStats(void);
void YTMULyricsCacheClearAll(void);
NSString *YTMULyricsContentHash(NSString *videoID);
NSArray  *YTMULyricsCacheEntries(void);
void YTMULyricsPrecacheQueue(NSArray *videoIDs, NSString *lang, BOOL useFull);
void YTMUPrefetchProviderLyrics(NSArray *videoIDs, NSString *lang);
// Streaming translation + typewriter reveal. CPS (characters per second) is
// cached because the lyric tick reads it every frame; the settings page calls
// the setter so a change takes effect without a respring.
double YTMUTypewriterCPS(void);
void YTMUTypewriterCPSSet(double cps);
BOOL YTMULyricsStreamTranslateEnabled(void);
// Per-song translation off (Chiu 2027-01-03): persisted on phone by
// videoId, only that song. Same-language lyrics are never translated.
BOOL YTMUTranslateOffForSong(NSString *videoID);
void YTMUSetTranslateOffForSong(NSString *videoID, BOOL off);
BOOL YTMULyricsTextSameLanguageAsTarget(NSString *sample);
// Live snapshot of the streaming path for the Debug settings page.
NSDictionary *YTMUDebugStreamStatus(void);
void YTMUAutoSyncIfDue(void);
NSString *YTMUResolveCurrentVideoID(void);
UIViewController *topMostViewController(void);
BOOL isLyricsEngagementPanel(UIViewController *vc);
BOOL isLyricsViewVisibleOnScreen(void);
void openLyricsFromViewController(UIViewController *parentVC);
void openLyricsFullscreenForLandscape(void);
void YTMURegisterLandscapeAutoOpen(void);
BOOL YTMUIsInterfaceLandscape(void);

UIColor *YTMUAdaptiveInk(CGFloat darkAlpha, CGFloat lightAlpha);
UIColor *YTMUAdaptiveFill(void);
UIColor *YTMUAdaptiveShadow(void);

// Music Haptics (iOS 18+ MediaAccessibility & CoreHaptics)
void YTMUTriggerSyllableHaptic(double durationSec);
void YTMUTriggerBeatHaptic(void);
void YTMUUpdateNowPlayingISRC(NSString *isrc);
BOOL YTMUIsSystemMusicHapticsActive(void);
BOOL YTMUHasSystemHapticTrack(void);
NSString *YTMUCurrentNowPlayingISRC(void);
NSString *YTMUCurrentNowPlayingTitle(void);
NSString *YTMUCurrentNowPlayingArtist(void);
void YTMUTestHapticPulse(NSInteger intensity);
float YTMUCurrentAudioLevel(void);
// Taptic Speaker: feed the DOWNLOADED song's audio to the Taptic Engine as a
// CHHapticEventTypeAudioCustom event -- the motor renders the whole waveform
// while normal playback continues (double stream). Play uses the current
// playback position; Stop kills the motor copy.
BOOL YTMUTapticSpeakerPlay(void);
void YTMUTapticDebugAB(void (^progress)(NSUInteger), void (^completion)(BOOL));
void YTMUTapticRefreshPreferences(void);
void YTMUTapticSpeakerStop(void);
BOOL YTMUTapticSpeakerIsActive(void);
// Second stream for Sing: prepares the song's audio for the separator but
// never changes the Sing mode, the player, or the mic bar.
BOOL YTMUSingStreamIsActive(void);
void YTMUSingStreamSetActive(BOOL active);
// Light theme: when enabled, the app follows the iOS light/dark appearance
// (and takes priority over the OLED dark switch). Active = enabled AND the
// SYSTEM is currently light; read live, no cache, so trait changes apply
// on the next layout pass.
BOOL YTMULightThemeEnabled(void);
BOOL YTMULightThemeActive(void);
void YTMUApplyLightThemeAppearance(void);
BOOL YTMUSingUnlocked(void);
// Render-chain Sing (Source/SingRenderTap.x): the Vitrine architecture
// in an MTAudioProcessingTap delay line. LeadSeconds is what the
// reported clock must give back so lyrics match what is heard.
// The SSE lyrics stream (Source/LyricsStream.x owns the client class;
// Logos does not share classes across translation units, so the merged
// view opens the SAME stream through this factory instead of growing a
// second reader). Returns the client, retained by the caller; cancel
// through YTMUCancelLyricsStream. Callbacks fire on the main queue.
id YTMUOpenLyricsStream(NSURL *url,
                        void (^onEvent)(NSString *name, NSDictionary *json),
                        void (^onError)(void),
                        void (^onClose)(void));
void YTMUCancelLyricsStream(id client);
BOOL YTMUSingRenderActive(void);
double YTMUSingRenderLeadSeconds(void);
void YTMUSingRenderSetMode(NSInteger mode);
// Attach the local MDX tap to the last app playback item seen, for a
// stem picked (or This iPhone re-selected) mid-song, when no play /
// replaceCurrentItem event is coming to attach it. Returns YES when a
// tap is live or attach was initiated on a candidate item; NO in
// Server mode, in Normal mode, or with no candidate, so callers can
// fall back to the prepared-audio second-player path.
BOOL YTMUSingRenderAttachCurrent(void);
BOOL YTMUInterfaceIsLight(UIView *v);

#ifdef __cplusplus
}
#endif

#endif
