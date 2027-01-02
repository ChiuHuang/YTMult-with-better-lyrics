#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <CoreHaptics/CoreHaptics.h>
#import <MediaPlayer/MediaPlayer.h>
#import <AVFoundation/AVFoundation.h>
#import "Utils/MobileFFmpeg/MobileFFmpeg.h"
#import "Utils/MobileFFmpeg/MobileFFmpegConfig.h"
#import <stdatomic.h>
#import <math.h>
#import <stdint.h>
#import <mach/mach_time.h>
#import <string.h>
#import "LyricsShared.h"
#import "VocalSeparation.h"

static BOOL sTapticABActive, sTapticABPending;

static void YTMUAudioNote(NSString *source, NSString *message) {
    NSLog(@"[%@] %@", source, message);
    YTMUDebugDeviceNoteLog(source, message);
}

static NSMutableArray<NSString *> *YTMUISRCRecentLogLines;
static atomic_uint_fast64_t YTMUAudioLastHostTime;
static atomic_uint_fast32_t YTMUAudioOnsetSequence;
static atomic_uint_fast32_t YTMUAudioPeakBits;
static mach_timebase_info_data_t YTMUHostTimebase;
static uint64_t YTMUHostTimeNow(void) {
    return mach_absolute_time();
}

static uint64_t YTMUHostTicksToNanos(uint64_t ticks) {
    return YTMUHostTimebase.denom ? (ticks * YTMUHostTimebase.numer) / YTMUHostTimebase.denom : 0;
}

static float YTMUFloatFromBits(uint32_t value) {
    union { float f; uint32_t u; } bits = {.u = value};
    return bits.f;
}

static void YTMULogISRC(NSString *message) {
    if (!message.length) return;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ YTMUISRCRecentLogLines = [NSMutableArray array]; });
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"%@ %@",
                      [formatter stringFromDate:[NSDate date]], message];
    @synchronized (YTMUISRCRecentLogLines) {
        [YTMUISRCRecentLogLines addObject:line];
        if (YTMUISRCRecentLogLines.count > 60) {
            [YTMUISRCRecentLogLines removeObjectsInRange:NSMakeRange(0, YTMUISRCRecentLogLines.count - 60)];
        }
    }
    NSLog(@"[YTMU-ISRC] %@", message);
    sendDebugLog([@"[ISRC] " stringByAppendingString:message]);
}

// Both the player metadata hook and asynchronous lookup must use the same key;
// otherwise each Now Playing refresh can make an in-flight result look stale.
static NSString *YTMUISRCTrackKey(NSString *title, NSString *artist, NSString *videoID) {
    return [NSString stringWithFormat:@"v2|%@|%@|%@",
            [title.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet],
            [artist.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet],
            videoID ?: @""];
}

static void YTMUReportISRCStatus(NSString *videoID, NSString *title, NSString *artist,
                                 NSString *source, NSString *state, NSString *isrc) {
    if (!title.length && !artist.length && !videoID.length) return;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/api/isrc/report", YTMUApiBase()]];
    if (!url) return;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                          cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                      timeoutInterval:3.0];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    NSMutableDictionary *body = [@{@"video_id": videoID ?: @"", @"title": title ?: @"",
                                   @"artist": artist ?: @"", @"source": source ?: @"none",
                                   @"state": state ?: @"lookup failed"} mutableCopy];
    if (isrc.length) body[@"isrc"] = [isrc uppercaseString];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    if (request.HTTPBody) [[[NSURLSession sharedSession] dataTaskWithRequest:request] resume];
}

// MAMusicHapticsManager — MediaAccessibility (iOS 18+)
// System drives haptic playback automatically via ISRC lookup on Apple servers.
// We supply the ISRC by querying MusicBrainz on each song change, while our
// own CoreHaptics engine provides real-time syllable and beat haptics.
@interface MAMusicHapticsManager : NSObject
+ (instancetype)sharedManager;
@property (nonatomic, readonly) BOOL isActive;
- (void)checkHapticTrackAvailabilityForMedia:(NSString *)isrc
                           completionHandler:(void(^)(BOOL available))handler;
@end

// ---- Preference helpers ----
static BOOL YTMU(NSString *key) {
    NSDictionary *dict = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    // Default musicHaptics to YES if not set yet
    if (dict && dict[key] != nil) {
        return [dict[key] boolValue];
    }
    if ([key isEqualToString:@"musicHaptics"]) return YES;
    if ([key isEqualToString:@"tapticSpeaker"]) return YES;
    // Our CoreHaptics fallback is ON until the user turns it off so the
    // system's own Music Haptics (iOS 18) can be tested as the only source.
    if ([key isEqualToString:@"musicHapticsFallback"]) return YES;
    return NO;
}
static NSInteger YTMUInt(NSString *key, NSInteger dflt) {
    NSDictionary *dict = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    id val = dict[key];
    return val ? [val integerValue] : dflt;
}

static NSString *YTMUNormalizedMusicText(NSString *value) {
    NSString *lower = [[value lowercaseString] stringByFoldingWithOptions:NSDiacriticInsensitiveSearch
                                                                    locale:[NSLocale currentLocale]];
    NSArray *parts = [lower componentsSeparatedByCharactersInSet:
                      [[NSCharacterSet alphanumericCharacterSet] invertedSet]];
    return [[parts filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]]
            componentsJoinedByString:@" "];
}

static NSString *YTMUArtistCredit(NSDictionary *recording) {
    NSMutableArray *names = [NSMutableArray array];
    for (id entry in [recording[@"artist-credit"] isKindOfClass:[NSArray class]] ? recording[@"artist-credit"] : @[]) {
        if ([entry isKindOfClass:[NSDictionary class]]) {
            NSString *name = entry[@"name"];
            NSDictionary *artist = [entry[@"artist"] isKindOfClass:[NSDictionary class]] ? entry[@"artist"] : nil;
            if (!name.length) name = artist[@"name"];
            if (name.length) [names addObject:name];
        }
    }
    return [names componentsJoinedByString:@" "];
}

// ---- Manager ----
@interface YTMUMusicHapticsManager : NSObject
@property (nonatomic, strong) CHHapticEngine *engine;
@property (nonatomic, assign) BOOL isEngineRunning;
@property (nonatomic, copy)   NSString *currentISRC;
@property (nonatomic, copy)   NSString *lastISRCTrackKey;
@property (nonatomic, copy)   NSString *currentTitle;
@property (nonatomic, copy)   NSString *currentArtist;
@property (nonatomic, copy)   NSString *currentVideoID;
@property (nonatomic, copy)   NSString *isrcSource;
@property (nonatomic, copy)   NSString *isrcLookupState;
@property (nonatomic, assign) NSTimeInterval lastTriggerTime;
@property (nonatomic, assign) BOOL systemHasTrackForCurrentSong;
@property (nonatomic, copy)   NSString *lastQueriedKey;
@property (nonatomic, copy)   NSString *currentLookupKey;
@property (nonatomic, strong) NSMutableDictionary *isrcCache;
@property (nonatomic, assign) BOOL lookupInFlight;
@property (nonatomic, copy) NSDictionary *pendingISRCRequest;
@property (nonatomic, strong) NSTimer *audioHapticsTimer;
@property (nonatomic, assign) uint32_t lastAudioOnsetSequence;
@property (nonatomic, assign) BOOL audioTapReadable;
// ---- Taptic Speaker: the song's own audio rendered by the Taptic Engine ----
@property (nonatomic, strong) id<CHHapticAdvancedPatternPlayer> tapticPlayer;
@property (nonatomic, assign) CHHapticAudioResourceID tapticResourceID;
@property (nonatomic, assign) BOOL tapticResourceRegistered;
@property (nonatomic, copy)   NSString *tapticVid;
@property (nonatomic, assign) double tapticDuration;
@property (nonatomic, assign) double tapticBaseOffset;
@property (nonatomic, assign) double tapticBaseEngineTime;
@property (nonatomic, assign) BOOL tapticPaused;
@property (nonatomic, assign) BOOL tapticPreparing;
@property (nonatomic, copy) NSString *manualTapticVid;
@property (nonatomic, copy) NSString *stoppedTapticVid;
@property (nonatomic, strong) CHHapticPattern *chunkPattern;
@property (nonatomic, assign) double lastTapticPlaybackTime;
@property (nonatomic, assign) NSInteger tapticFrozenChecks;
// Live mode (streamed songs): the captured googlevideo URL is streamed in
// TAPTIC_LIVE_CHUNK_LEN second chunks -- convert one chunk, play it, chain
// the next. Lag behind the song is one conversion (~1-2 s).
@property (nonatomic, assign) BOOL tapticLiveMode;
@property (nonatomic, copy)   NSString *tapticLiveURL;
@property (nonatomic, assign) NSInteger tapticLiveChunk;        // chunk now playing
@property (nonatomic, assign) NSInteger tapticLiveResourceChunk;// chunk whose caf is registered
@property (nonatomic, assign) NSInteger tapticLiveWaitingChunk; // chunk we poll for (NSNotFound = none)
@property (nonatomic, assign) double tapticLiveWaitSince;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *tapticLiveConverting;
// Server Music Haptics: events (levels + taps) analyzed on the server,
// scheduled here against the song position. No local PCM conversion.
@property (nonatomic, copy) NSDictionary *serverEvents;
@property (nonatomic, copy) NSString *serverEventsVid;
@property (nonatomic, strong) id<CHHapticAdvancedPatternPlayer> serverHapticsPlayer;
@property (nonatomic, assign) NSInteger serverHapticsSegment;
@property (nonatomic, assign) BOOL serverHapticsLoading;
@property (nonatomic, assign) BOOL serverHapticsPaused;
@property (nonatomic, assign) double serverHapticsLastPos;
@property (nonatomic, assign) double serverHapticsLastAdvanceAt;
+ (instancetype)sharedInstance;
- (BOOL)isSystemMusicHapticsActive;
- (void)triggerSyllableHapticWithDuration:(NSTimeInterval)duration;
- (void)triggerBeatHaptic;
- (void)updateISRC:(NSString *)isrc;
- (void)lookupISRCForTitle:(NSString *)title artist:(NSString *)artist videoID:(NSString *)videoID;
- (void)scheduleISRCLookupForTitle:(NSString *)title artist:(NSString *)artist videoID:(NSString *)videoID;
- (void)lookupMusicBrainzForTitle:(NSString *)title artist:(NSString *)artist key:(NSString *)key;
- (BOOL)shouldUseNativeMusicHaptics;
- (void)setupAudioHapticsMonitor;
- (void)audioHapticsMonitorTick;
- (void)triggerAudioTransientWithPeak:(float)peak;
- (void)completeISRCRequest;
- (void)playTransientWithIntensity:(float)intensity sharpness:(float)sharpness;
- (void)tapticHandlePlaybackState:(NSDictionary *)info;
- (void)tapticPlayVid:(NSString *)vid offset:(double)offset;
- (void)tapticPlayLiveVid:(NSString *)vid offset:(double)offset;
- (void)tapticRealignTo:(double)offset;
- (void)tapticTeardown;
- (void)tapticMonitorTick;
- (void)serverHapticsTick;
- (void)serverHapticsStop;
- (void)loadServerEventsForVid:(NSString *)vid;
@end

@implementation YTMUMusicHapticsManager

+ (instancetype)sharedInstance {
    static YTMUMusicHapticsManager *s = nil;
    static dispatch_once_t t;
    dispatch_once(&t, ^{ s = [[self alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lastTriggerTime = 0.0;
        _systemHasTrackForCurrentSong = NO;
        _lookupInFlight = NO;
        _isrcCache = [NSMutableDictionary dictionary];
        [self setupCoreHaptics];
        [self observeSystemHaptics];
        dispatch_async(dispatch_get_main_queue(), ^{ [self setupAudioHapticsMonitor]; });
    }
    return self;
}

// ---- CoreHaptics setup ----
- (void)setupCoreHaptics {
    if (![CHHapticEngine capabilitiesForHardware].supportsHaptics) {
        NSLog(@"[YTMU-Haptics] Device hardware does not support CoreHaptics");
        return;
    }
    NSError *err = nil;
    self.engine = [[CHHapticEngine alloc] initAndReturnError:&err];
    if (err || !self.engine) {
        NSLog(@"[YTMU-Haptics] Failed to init CHHapticEngine: %@", err);
        self.engine = nil;
        return;
    }
    __weak typeof(self) ws = self;
    self.engine.resetHandler = ^{
        NSLog(@"[YTMU-Haptics] CHHapticEngine reset handler triggered");
        [ws startEngineIfNeeded];
    };
    self.engine.stoppedHandler = ^(CHHapticEngineStoppedReason r) {
        NSLog(@"[YTMU-Haptics] CHHapticEngine stopped (reason %ld)", (long)r);
        __strong typeof(ws) s = ws;
        if (s) s.isEngineRunning = NO;
    };
}

- (void)startEngineIfNeeded {
    if (!self.engine || self.isEngineRunning) return;
    NSError *err = nil;
    [self.engine startAndReturnError:&err];
    self.isEngineRunning = (err == nil);
    if (err) {
        NSLog(@"[YTMU-Haptics] CHHapticEngine start failed: %@", err);
    } else {
        NSLog(@"[YTMU-Haptics] CHHapticEngine started successfully");
    }
}

// ---- System Music Haptics observation ----
- (void)observeSystemHaptics {
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(systemHapticsStatusChanged:)
                                                 name:@"MAMusicHapticsManagerActiveStatusDidChangeNotification"
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appDidBecomeActive:)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
}

- (void)systemHapticsStatusChanged:(NSNotification *)note {
    NSLog(@"[YTMU-Haptics] System Music Haptics active status changed: active=%d", [self isSystemMusicHapticsActive]);
}

- (void)appDidBecomeActive:(NSNotification *)note {
    if (self.currentISRC.length) {
        [self checkSystemTrackAvailabilityForISRC:self.currentISRC];
    }
}

- (BOOL)isSystemMusicHapticsActive {
    Class cls = NSClassFromString(@"MAMusicHapticsManager");
    if (!cls) return NO;
    @try {
        id mgr = [cls performSelector:@selector(sharedManager)];
        if ([mgr respondsToSelector:@selector(isActive)]) {
            NSNumber *v = [mgr valueForKey:@"isActive"];
            return [v boolValue];
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

- (void)completeISRCRequest {
    self.lookupInFlight = NO;
    NSDictionary *pending = self.pendingISRCRequest;
    if (!pending) return;
    if (![self.currentLookupKey isEqualToString:pending[@"key"]]) {
        self.pendingISRCRequest = nil;
        return;
    }
    self.pendingISRCRequest = nil;
    NSString *title = pending[@"title"];
    NSString *artist = pending[@"artist"];
    NSString *videoID = pending[@"videoID"];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self lookupISRCForTitle:title artist:artist videoID:videoID];
    });
}

- (void)checkSystemTrackAvailabilityForISRC:(NSString *)isrc {
    if (!isrc.length) { self.systemHasTrackForCurrentSong = NO; return; }
    Class cls = NSClassFromString(@"MAMusicHapticsManager");
    if (!cls) { self.systemHasTrackForCurrentSong = NO; return; }
    @try {
        id mgr = [cls performSelector:@selector(sharedManager)];
        SEL sel = NSSelectorFromString(@"checkHapticTrackAvailabilityForMedia:completionHandler:");
        if ([mgr respondsToSelector:sel]) {
            __weak typeof(self) ws = self;
            void (^cb)(BOOL) = ^(BOOL avail) {
                __strong typeof(ws) s = ws;
                if (s) {
                    s.systemHasTrackForCurrentSong = avail;
                    NSLog(@"[YTMU-Haptics] checkHapticTrackAvailability for %@: %d", isrc, avail);
                }
            };
            NSMethodSignature *sig = [mgr methodSignatureForSelector:sel];
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:mgr];
            [inv setSelector:sel];
            [inv setArgument:&isrc atIndex:2];
            [inv setArgument:&cb atIndex:3];
            [inv invoke];
        }
    } @catch (__unused NSException *e) {
        self.systemHasTrackForCurrentSong = NO;
    }
}

// ---- Playgeet first, server-cached by video ID, then MusicBrainz ----
// setNowPlayingInfo can fire during a song change with the NEW title while the
// player still reports the PREVIOUS song's video id (YTMUResolveCurrentVideoID
// lags the now-playing dict by about a second on every transition -- the
// 2026-11-16 capture shows each song's first report under the previous vid).
// A lookup started on that pair asks the server about the wrong video id, and
// the server's video-id cache answers with the previous song's ISRC, which the
// device then attaches to this song. Debounce instead: fire the lookup a
// second later and re-read the manager's CURRENT title/artist/vid, which the
// corrected setNowPlayingInfo call has settled by then.
- (void)scheduleISRCLookupForTitle:(NSString *)title artist:(NSString *)artist videoID:(NSString *)videoID {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.currentTitle = title;
        self.currentArtist = artist;
        self.currentVideoID = videoID ?: @"";
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSString *t = self.currentTitle;
            NSString *a = self.currentArtist;
            NSString *v = self.currentVideoID;
            if (!t.length || !a.length) return;
            // Cross-song guard (2026-12-25 capture): the debounce pair can
            // still be crossed -- NEW videoID with the PREVIOUS song's
            // title/artist -- when the now-playing dict and the resolved
            // video id settle in the opposite order. The server then
            // ranks a Soundcharts-by-title hit under the new video id.
            // Verify against the player's own videoDetails for the
            // CURRENT video before firing; a mismatch drops this pair
            // and the settled hook call reschedules with the right one.
            @try {
                YTPlayerViewController *pl = g_activePlayer;
                if (pl && [pl respondsToSelector:@selector(playerResponse)]) {
                    id resp = pl.playerResponse;
                    id data = (resp && [resp respondsToSelector:@selector(playerData)]) ? [resp valueForKey:@"playerData"] : nil;
                    id det = (data && [data respondsToSelector:@selector(videoDetails)]) ? [data valueForKey:@"videoDetails"] : nil;
                    NSString *detTitle = (det && [det respondsToSelector:@selector(title)]) ? [[det valueForKey:@"title"] copy] : nil;
                    NSString *detAuthor = (det && [det respondsToSelector:@selector(author)]) ? [[det valueForKey:@"author"] copy] : nil;
                    if (detTitle.length && detAuthor.length) {
                        NSString *lt = t.lowercaseString, *la = a.lowercaseString;
                        NSString *ldt = detTitle.lowercaseString, *lda = detAuthor.lowercaseString;
                        BOOL titleMatch = [ldt containsString:lt] || [lt containsString:ldt];
                        BOOL artistMatch = [lda containsString:la] || [la containsString:lda];
                        if (!titleMatch && !artistMatch) {
                            YTMULogISRC([NSString stringWithFormat:@"Dropped crossed lookup pair vid=%@ title=%@ artist=%@ (details: %@ / %@)", v, t, a, detTitle, detAuthor]);
                            return;
                        }
                    }
                }
            } @catch (__unused NSException *e) { }
            [self lookupISRCForTitle:t artist:a videoID:v];
        });
    });
}

- (void)lookupISRCForTitle:(NSString *)title artist:(NSString *)artist videoID:(NSString *)videoID {
    if (!title.length || !artist.length) return;

    self.currentTitle = title;
    self.currentArtist = artist;
    self.currentVideoID = videoID ?: @"";

    // Bump local lookup cache so prior provider misses do not suppress the
    // new Playgeet-first lookup.
    NSString *key = YTMUISRCTrackKey(title, artist, videoID);
    self.currentLookupKey = key;

    if ([key isEqualToString:self.lastQueriedKey]) return;

    NSString *cached = self.isrcCache[key];
    if (cached) {
        self.lastQueriedKey = key;
        self.isrcSource = @"ISRC cache";
        self.isrcLookupState = cached.length ? @"Resolved from cache" : @"No ISRC in cache";
        [self updateISRC:cached];
        YTMULogISRC([NSString stringWithFormat:@"ISRC cache %@ for %@", cached.length ? @"hit" : @"miss", videoID.length ? videoID : key]);
        YTMUReportISRCStatus(videoID, title, artist, @"playgeet cache",
                             cached.length ? @"resolved" : @"no ISRC found", cached);
        return;
    }

    if ([self.isrcCache objectForKey:key] != nil) {
        self.isrcSource = @"ISRC cache";
        self.isrcLookupState = @"No ISRC in cache";
        YTMUReportISRCStatus(videoID, title, artist, @"playgeet cache", @"no ISRC found", nil);
        return; // previous miss
    }

    if (self.lookupInFlight) {
        self.isrcLookupState = @"Waiting for previous lookup";
        YTMULogISRC([NSString stringWithFormat:@"Skipped %@; another lookup is still running", videoID.length ? videoID : key]);
        self.pendingISRCRequest = @{@"title": [title copy], @"artist": [artist copy],
                                   @"videoID": [videoID copy] ?: @"", @"key": key};
        YTMUReportISRCStatus(videoID, title, artist,
                             videoID.length == 11 ? @"playgeet" : @"musicbrainz",
                             @"waiting for previous lookup", nil);
        return;
    }
    self.lastQueriedKey = key;
    self.currentLookupKey = key;
    self.lookupInFlight = YES;

    self.systemHasTrackForCurrentSong = NO;
    self.currentISRC = nil;
    self.isrcSource = videoID.length == 11 ? @"Playgeet → Soundcharts → MusicBrainz" : @"MusicBrainz";
    self.isrcLookupState = videoID.length == 11 ? @"Looking up Playgeet" : @"Looking up MusicBrainz (no video ID)";
    YTMULogISRC([NSString stringWithFormat:@"Lookup started videoID=%@ source=%@",
                 videoID.length ? videoID : @"(none)", self.isrcSource]);
    YTMUReportISRCStatus(videoID, title, artist,
                         videoID.length == 11 ? @"soundcharts" : @"musicbrainz",
                         videoID.length == 11 ? @"client lookup started" : @"looking up MusicBrainz", nil);

    if (videoID.length == 11) {
        NSString *urlString = [NSString stringWithFormat:@"%@/api/isrc/lookup", YTMUApiBase()];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]
                                                               cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                           timeoutInterval:5.0];
        request.HTTPMethod = @"POST";
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        NSError *bodyError = nil;
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"video_id": videoID,
                                                                      @"title": title ?: @"",
                                                                      @"artist": artist ?: @""}
                                                           options:0 error:&bodyError];
        if (bodyError || !request.HTTPBody) {
            self.lookupInFlight = NO;
            self.isrcLookupState = @"Could not create ISRC lookup; trying MusicBrainz";
            YTMULogISRC([NSString stringWithFormat:@"ISRC request serialization failed (%@)", bodyError.localizedDescription ?: @"unknown error"]);
            [self lookupMusicBrainzForTitle:title artist:artist key:key];
            return;
        }
        self.isrcLookupState = @"Looking up Playgeet (Soundcharts fallback)";
        __weak typeof(self) weakSelf = self;
        [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSString *isrc = [json[@"isrc"] isKindOfClass:[NSString class]] ? [json[@"isrc"] uppercaseString] : nil;
            if (isrc.length != 12) isrc = nil;
            if (isrc.length) {
                NSString *source = [json[@"source"] isKindOfClass:[NSString class]] ? json[@"source"] : @"unknown";
                YTMULogISRC([NSString stringWithFormat:@"%@ resolved videoID=%@ ISRC=%@", source, videoID, isrc]);
                dispatch_async(dispatch_get_main_queue(), ^{
                    // The video id that started this lookup can be stale: during
                    // a song change the now-playing dict names the new track
                    // while the player still reports the previous vid, and the
                    // server's cache is keyed by video id -- such a request
                    // answers with the PREVIOUS song's ISRC. Only cache and
                    // attach when the player still names the video this
                    // lookup asked about.
                    NSString *vidNow = YTMUResolveCurrentVideoID() ?: @"";
                    BOOL vidStillCurrent = videoID.length != 11 || [vidNow isEqualToString:videoID];
                    if (vidStillCurrent) strongSelf.isrcCache[key] = isrc;
                    if (vidStillCurrent && [strongSelf.currentLookupKey isEqualToString:key]) {
                        strongSelf.isrcSource = source;
                        strongSelf.isrcLookupState = @"Resolved";
                        YTMUReportISRCStatus(videoID, title, artist, [source containsString:@"playgeet"] ? @"playgeet" : @"soundcharts", @"resolved", isrc);
                        [strongSelf updateISRC:isrc];
                    }
                });
                [strongSelf completeISRCRequest];
                return;
            }
            NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            YTMULogISRC([NSString stringWithFormat:@"Playgeet/Soundcharts returned no ISRC (HTTP %ld, %@); falling back to MusicBrainz",
                         (long)status, error.localizedDescription ?: @"no transport error"]);
            if ([strongSelf.currentLookupKey isEqualToString:key]) {
                strongSelf.isrcLookupState = error ? @"ISRC lookup failed; trying MusicBrainz" : @"No ISRC from Playgeet/Soundcharts; trying MusicBrainz";
                YTMUReportISRCStatus(videoID, title, artist, @"playgeet", @"waiting for Playgeet", nil);
                [strongSelf lookupMusicBrainzForTitle:title artist:artist key:key];
            } else {
                [strongSelf completeISRCRequest];
            }
        }] resume];
        return;
    }

    [self lookupMusicBrainzForTitle:title artist:artist key:key];
}

- (void)lookupMusicBrainzForTitle:(NSString *)title artist:(NSString *)artist key:(NSString *)key {
    // Artist strings from YouTube Music frequently combine featured artists
    // differently from MusicBrainz (e.g. "X, Y" vs "X feat. Y"). Search by
    // exact recording title, then rank candidates against every credited artist.
    NSString *safeTitle = [[title stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                           stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    NSString *requestTitle = [title copy] ?: @"";
    NSString *requestArtist = [artist copy] ?: @"";
    NSString *requestVideoID = [self.currentVideoID copy] ?: @"";
    NSString *requestKey = [key copy] ?: @"";
    BOOL requestIsCurrent = [self.currentLookupKey isEqualToString:requestKey];
    NSURLComponents *components = [NSURLComponents componentsWithString:@"https://musicbrainz.org/ws/2/recording/"];
    components.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"query" value:[NSString stringWithFormat:@"recording:\"%@\"", safeTitle]],
        [NSURLQueryItem queryItemWithName:@"inc" value:@"isrcs"],
        [NSURLQueryItem queryItemWithName:@"limit" value:@"25"],
        [NSURLQueryItem queryItemWithName:@"fmt" value:@"json"]
    ];
    NSURL *url = components.URL;

    if (requestIsCurrent) {
        self.isrcSource = @"MusicBrainz";
        self.isrcLookupState = @"Looking up MusicBrainz";
        YTMUReportISRCStatus(requestVideoID, requestTitle, requestArtist,
                             @"musicbrainz", @"looking up MusicBrainz", nil);
    }
    YTMULogISRC([NSString stringWithFormat:@"Trying MusicBrainz videoID=%@",
                 requestVideoID.length ? requestVideoID : @"(none)"]);

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                       cachePolicy:NSURLRequestReturnCacheDataElseLoad
                                                   timeoutInterval:8.0];
    [req setValue:@"YTMusicUltimate/1.0 (ct@chiuhuang.dev)" forHTTPHeaderField:@"User-Agent"];

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];

    __weak typeof(self) ws = self;
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            __strong typeof(ws) s = ws;
            if (!s) return;

            if (err || !data) {
                NSLog(@"[YTMU-Haptics] MusicBrainz query failed: %@", err);
                if ([s.currentLookupKey isEqualToString:requestKey]) {
                    s.isrcLookupState = [NSString stringWithFormat:@"MusicBrainz request failed: %@", err.localizedDescription ?: @"no response"];
                    YTMULogISRC(s.isrcLookupState);
                    YTMUReportISRCStatus(requestVideoID, requestTitle, requestArtist, @"error", @"lookup failed", nil);
                }
                [s completeISRCRequest];
                return;
            }

            NSError *jsonErr = nil;
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data
                                                                 options:0
                                                                   error:&jsonErr];
            if (jsonErr || !json) {
                NSLog(@"[YTMU-Haptics] MusicBrainz JSON parse failed: %@", jsonErr);
                if ([s.currentLookupKey isEqualToString:requestKey]) {
                    s.isrcLookupState = [NSString stringWithFormat:@"MusicBrainz response parse failed: %@", jsonErr.localizedDescription ?: @"invalid JSON"];
                    YTMULogISRC(s.isrcLookupState);
                    YTMUReportISRCStatus(requestVideoID, requestTitle, requestArtist, @"error", @"lookup failed", nil);
                }
                [s completeISRCRequest];
                return;
            }

            NSArray *recordings = [json[@"recordings"] isKindOfClass:[NSArray class]] ? json[@"recordings"] : @[];
            NSString *wantedTitle = YTMUNormalizedMusicText(requestTitle);
            NSString *wantedArtist = YTMUNormalizedMusicText(requestArtist);
            NSString *foundISRC = nil;
            NSInteger bestScore = NSIntegerMin;
            for (NSDictionary *rec in recordings) {
                NSArray *isrcs = [rec[@"isrcs"] isKindOfClass:[NSArray class]] ? rec[@"isrcs"] : @[];
                if (!isrcs.count) continue;
                NSString *candidateTitle = YTMUNormalizedMusicText([rec[@"title"] isKindOfClass:[NSString class]] ? rec[@"title"] : @"");
                NSString *candidateArtist = YTMUNormalizedMusicText(YTMUArtistCredit(rec) ?: @"");
                if (!candidateTitle.length || !wantedTitle.length) continue;
                NSInteger score = [candidateTitle isEqualToString:wantedTitle] ? 100 :
                                  ([candidateTitle containsString:wantedTitle] || [wantedTitle containsString:candidateTitle] ? 40 : 0);
                BOOL artistMatch = NO;
                if ([candidateArtist isEqualToString:wantedArtist]) { score += 80; artistMatch = YES; }
                else if (wantedArtist.length && ([candidateArtist containsString:wantedArtist] || [wantedArtist containsString:candidateArtist])) { score += 50; artistMatch = YES; }
                else {
                    for (NSString *part in [wantedArtist componentsSeparatedByString:@" "]) {
                        if (part.length > 2 && [candidateArtist containsString:part]) { score += 8; artistMatch = YES; }
                    }
                }
                if (!artistMatch) continue;
                score += [rec[@"score"] integerValue] / 10;
                if (score > bestScore) {
                    bestScore = score;
                    foundISRC = [isrcs.firstObject isKindOfClass:[NSString class]] ? isrcs.firstObject : nil;
                }
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                // Same stale-vid guard as the Playgeet path: a lookup that
                // started under the PREVIOUS song's video id (the now-playing
                // dict leads the player's reported vid by about a second on a
                // song change) must not cache or attach anything.
                NSString *vidNow = YTMUResolveCurrentVideoID() ?: @"";
                BOOL vidStillCurrent = requestVideoID.length != 11 || [vidNow isEqualToString:requestVideoID];
                if (vidStillCurrent) s.isrcCache[requestKey] = foundISRC ?: @"";
                BOOL resultStillCurrent = [s.currentLookupKey isEqualToString:requestKey];
                if (resultStillCurrent) {
                    s.isrcSource = @"MusicBrainz";
                    s.isrcLookupState = foundISRC.length ? @"Resolved" : @"No ISRC found";
                    YTMULogISRC([NSString stringWithFormat:@"MusicBrainz result videoID=%@ ISRC=%@",
                                 requestVideoID.length ? requestVideoID : @"(none)", foundISRC ?: @"(none)"]);
                    YTMUReportISRCStatus(requestVideoID, requestTitle, requestArtist, @"musicbrainz",
                                         foundISRC.length ? @"resolved" : @"no ISRC found", foundISRC);
                }

                if (foundISRC.length && vidStillCurrent && resultStillCurrent) {
                    [s updateISRC:foundISRC];
                }
                [s completeISRCRequest];
            });
        }];
    [task resume];
}

// ---- ISRC injection ----
- (void)updateISRC:(NSString *)isrc {
    if ([isrc isEqualToString:self.currentISRC]) return;
    self.currentISRC = isrc;
    self.lastISRCTrackKey = self.currentLookupKey;
    self.systemHasTrackForCurrentSong = NO;

    if (!isrc.length) return;

    NSLog(@"[YTMU-Haptics] Updating NowPlayingInfo with ISRC: %@", isrc);
    // A lookup that started under the previous song's key can still be in
    // flight when the now-playing dict moves on. Re-verify at fire time that
    // this ISRC still belongs to the track being published -- the system
    // now-playing dict is what the lock screen reads, and a stale write is
    // how the previous song's ISRC ends up on it.
    NSString *keyAtResolve = [self.currentLookupKey copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (keyAtResolve.length && ![self.currentLookupKey isEqualToString:keyAtResolve]) return;
        MPNowPlayingInfoCenter *center = [MPNowPlayingInfoCenter defaultCenter];
        NSDictionary *now = center.nowPlayingInfo;
        if (now) {
            NSMutableDictionary *mut = [now mutableCopy];
            mut[@"MPNowPlayingInfoPropertyInternationalStandardRecordingCode"] = isrc;
            center.nowPlayingInfo = mut;
        }
    });

    [self checkSystemTrackAvailabilityForISRC:isrc];
}

- (BOOL)shouldUseNativeMusicHaptics {
    // Defer only when iOS confirms an exact native haptic track for this ISRC.
    // Merely having Music Haptics enabled must never silence our fallback.
    return self.currentISRC.length > 0 && self.systemHasTrackForCurrentSong &&
           [self isSystemMusicHapticsActive];
}

- (void)setupAudioHapticsMonitor {
    if (self.audioHapticsTimer) return;
    self.lastAudioOnsetSequence = atomic_load_explicit(&YTMUAudioOnsetSequence, memory_order_relaxed);
    __weak typeof(self) weakSelf = self;
    self.audioHapticsTimer = [NSTimer timerWithTimeInterval:0.025 repeats:YES block:^(__unused NSTimer *timer) {
        [weakSelf audioHapticsMonitorTick];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.audioHapticsTimer forMode:NSRunLoopCommonModes];
}

- (void)audioHapticsMonitorTick {
    YTMUSingPlaybackTick();
    [self tapticMonitorTick];
    [self serverHapticsTick];
    // With the fallback off the audio tap has no consumer -- stop capturing
    // so the 40 Hz timer neither works nor wakes the CPU.
    BOOL shouldCapture = self.currentTitle.length > 0 && YTMU(@"musicHaptics") &&
        YTMU(@"musicHapticsFallback");
    if (!shouldCapture) {
        self.audioTapReadable = NO;
        self.lastAudioOnsetSequence = atomic_load_explicit(&YTMUAudioOnsetSequence, memory_order_relaxed);
        return;
    }

    uint64_t lastHostTime = atomic_load_explicit(&YTMUAudioLastHostTime, memory_order_acquire);
    uint64_t now = YTMUHostTimeNow();
    self.audioTapReadable = lastHostTime && now >= lastHostTime &&
        YTMUHostTicksToNanos(now - lastHostTime) < 1500000000ULL;
    if (!self.audioTapReadable) return;

    uint32_t sequence = atomic_load_explicit(&YTMUAudioOnsetSequence, memory_order_relaxed);
    if (sequence == self.lastAudioOnsetSequence) return;
    self.lastAudioOnsetSequence = sequence;
    if ([self shouldUseNativeMusicHaptics]) return;
    float peak = YTMUFloatFromBits(atomic_load_explicit(&YTMUAudioPeakBits, memory_order_relaxed));
    [self triggerAudioTransientWithPeak:peak];
}

- (void)triggerAudioTransientWithPeak:(float)peak {
    if (!YTMU(@"musicHaptics") || !YTMU(@"musicHapticsFallback") || [self shouldUseNativeMusicHaptics]) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastTriggerTime < 0.105) return;
    self.lastTriggerTime = now;

    NSInteger intensity = YTMUInt(@"musicHapticsIntensity", 1);
    float base = intensity == 0 ? 0.40f : (intensity == 2 ? 1.0f : 0.65f);
    float sharpness = intensity == 0 ? 0.45f : (intensity == 2 ? 1.0f : 0.65f);
    float energyScale = MIN(1.0f, MAX(0.72f, peak * 1.65f));
    // Preserve the user's strongest setting at full actuator intensity;
    // energy scaling only softens the Light and Medium profiles.
    float finalIntensity = intensity == 2 ? 1.0f : MIN(1.0f, base * energyScale);
    [self playTransientWithIntensity:finalIntensity sharpness:sharpness];
}

// ---- Haptic triggers ----
- (void)triggerSyllableHapticWithDuration:(NSTimeInterval)duration {
    if (!YTMU(@"musicHaptics") || !YTMU(@"musicHapticsFallback")) return;
    if ([self shouldUseNativeMusicHaptics]) return;
    // Lyric timing remains the fallback only when no live player PCM reaches
    // A live audio tap may own cues when the platform provides one safely.
    if (self.audioTapReadable) return;

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastTriggerTime < 0.070) return;
    self.lastTriggerTime = now;

    NSInteger intensity = YTMUInt(@"musicHapticsIntensity", 1);
    float fi = (intensity == 0) ? 0.40f : ((intensity == 2) ? 1.00f : 0.55f);
    float fs = (intensity == 0) ? 0.45f : ((intensity == 2) ? 1.00f : 0.60f);
    if (duration > 0.4) fi = MIN(1.0f, fi + 0.15f);

    NSLog(@"[YTMU-Haptics] Trigger syllable haptic (dur=%.2f, intensity=%.2f)", duration, fi);
    [self playTransientWithIntensity:fi sharpness:fs];
}

- (void)triggerBeatHaptic {
    if (!YTMU(@"musicHaptics") || !YTMU(@"musicHapticsFallback")) return;
    if ([self shouldUseNativeMusicHaptics]) return;
    if (self.audioTapReadable) return;

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastTriggerTime < 0.100) return;
    self.lastTriggerTime = now;

    NSInteger intensity = YTMUInt(@"musicHapticsIntensity", 1);
    float fi = (intensity == 0) ? 0.45f : ((intensity == 2) ? 1.00f : 0.65f);
    float fs = (intensity == 0) ? 0.50f : ((intensity == 2) ? 1.00f : 0.65f);

    NSLog(@"[YTMU-Haptics] Trigger beat haptic (intensity=%.2f)", fi);
    [self playTransientWithIntensity:fi sharpness:fs];
}

- (void)playTransientWithIntensity:(float)intensity sharpness:(float)sharpness {
    if (sTapticABActive) return;
    [self startEngineIfNeeded];
    if (self.engine && self.isEngineRunning) {
        NSDictionary *hapticDict = @{
            CHHapticPatternKeyPattern: @[
                @{
                    CHHapticPatternKeyEvent: @{
                        CHHapticPatternKeyEventType:      CHHapticEventTypeHapticTransient,
                        CHHapticPatternKeyTime:            @(0.0),
                        CHHapticPatternKeyEventDuration:   @(intensity >= 0.95f ? 0.08 : 0.04),
                        CHHapticPatternKeyEventParameters: @[
                            @{ CHHapticPatternKeyParameterID:    CHHapticEventParameterIDHapticIntensity,
                               CHHapticPatternKeyParameterValue: @(intensity) },
                            @{ CHHapticPatternKeyParameterID:    CHHapticEventParameterIDHapticSharpness,
                               CHHapticPatternKeyParameterValue: @(sharpness) }
                        ]
                    }
                }
            ]
        };
        NSError *err = nil;
        CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithDictionary:hapticDict error:&err];
        if (pattern && !err) {
            // The engine can stop between the isEngineRunning check and
            // here (system interruption on leave/lock); CoreHaptics
            // THROWS checkEngineRunning instead of failing softly --
            // that was the Build 517 crash on leaving the player.
            @try {
                id<CHHapticPatternPlayer> player = [self.engine createPlayerWithPattern:pattern error:&err];
                if (player && [player startAtTime:CHHapticTimeImmediate error:&err]) return;
            } @catch (NSException *e) {
                self.isEngineRunning = NO;
            }
        }
    }
    // UIKit fallback
    UIImpactFeedbackStyle style = (intensity > 0.75f) ? UIImpactFeedbackStyleHeavy
                                : (intensity > 0.50f) ? UIImpactFeedbackStyleMedium
                                                      : UIImpactFeedbackStyleLight;
    UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
    [gen prepare];
    [gen impactOccurred];
}

#pragma mark - Taptic Speaker
// Convert each PCM chunk's amplitude into continuous haptic events. Custom
// audio events target the audio output, not the motor.

#define TAPTIC_LIVE_CHUNK_LEN 10.0

// MobileFFmpeg.execute is synchronous and its internals assume one job at a
// time -- whole-file and chunk conversions share one serial queue.
static dispatch_queue_t YTMUTapticConvertQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("ytmu.taptic.convert", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

- (BOOL)acceptsTapticWork {
    if (sTapticABActive) return NO;
    // Server events own the motor for this track; the chunk pipeline stands down.
    if (YTMUMusicHapticsServerModeEnabled() && YTMUSingServerHapticsURL(g_currentVideoID)) return NO;
    if ([self.stoppedTapticVid isEqualToString:g_currentVideoID]) return NO;
    self.stoppedTapticVid = nil;
    return [self.manualTapticVid isEqualToString:g_currentVideoID] || (YTMU(@"musicHaptics") && YTMU(@"tapticSpeaker"));
}

- (NSString *)tapticCAPathForVid:(NSString *)vid {
    NSString *caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
    NSString *dir = [caches stringByAppendingPathComponent:@"YTMUTaptic"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:[vid stringByAppendingPathExtension:@"caf"]];
}

// Mono 16-bit PCM at 24 kHz: CoreHaptics takes plain .caf audio, and the
// motor cannot reproduce more than that anyway (11 MB for a 4 minute song).
- (BOOL)tapticConvertIfNeededForVid:(NSString *)vid {
    NSString *src = YTMULocalAudioPathForVideoID(vid);
    NSFileManager *fm = [NSFileManager defaultManager];
    if (src.length && ![fm fileExistsAtPath:src]) return NO;
    NSString *dst = [self tapticCAPathForVid:vid];
    if ([fm fileExistsAtPath:dst]) {
        NSDate *srcDate = [[fm attributesOfItemAtPath:src error:nil] fileModificationDate];
        NSDate *dstDate = [[fm attributesOfItemAtPath:dst error:nil] fileModificationDate];
        if (!srcDate || !dstDate || [dstDate compare:srcDate] != NSOrderedAscending) return YES;
        [fm removeItemAtPath:dst error:nil];
    }
    [MobileFFmpegConfig resetStatistics];
    NSString *cmd = [NSString stringWithFormat:@"-y -i \"%@\" -ac 1 -ar 24000 -c:a pcm_s16le \"%@\"", src, dst];
    long rc = [MobileFFmpeg execute:cmd];
    if (rc != 0 || ![fm fileExistsAtPath:dst]) {
        NSLog(@"[YTMU-Taptic] convert failed vid=%@ rc=%ld", vid, rc);
        return NO;
    }
    return YES;
}

- (void)tapticMarkAlignedAtOffset:(double)offset {
    self.tapticBaseOffset = offset;
    self.tapticBaseEngineTime = self.engine ? self.engine.currentTime : 0.0;
    self.lastTapticPlaybackTime = g_currentPlaybackTime;
    self.tapticFrozenChecks = 0;
}

- (void)tapticRealignTo:(double)offset {
    if (self.tapticLiveMode) {
        [self tapticLiveStartChunkAt:offset];
    } else {
        [self tapticStartAtOffset:offset];
    }
}

- (CHHapticPattern *)tapticPattern {
    if (self.tapticDuration <= 0) return nil;
    CHHapticEvent *event = [[CHHapticEvent alloc]
        initWithAudioResourceID:self.tapticResourceID
        parameters:@[[[CHHapticEventParameter alloc]
            initWithParameterID:CHHapticEventParameterIDAudioVolume value:1.0f]]
        relativeTime:0.0
        duration:self.tapticDuration];
    if (!event) return nil;
    return [[CHHapticPattern alloc] initWithEvents:@[event] parameters:@[] error:nil];
}

- (void)tapticStartAtOffset:(double)offset {
    [self startEngineIfNeeded];
    if (!self.engine || !self.tapticResourceRegistered || self.tapticDuration <= 0) return;
    @try { [self.tapticPlayer stopAtTime:CHHapticTimeImmediate error:nil]; } @catch (NSException *e) { self.isEngineRunning = NO; }
    self.tapticPlayer = nil;
    CHHapticPattern *pattern = [self tapticPattern];
    if (!pattern) return;
    NSError *perr = nil;
    id<CHHapticAdvancedPatternPlayer> player = nil;
    @try { player = [self.engine createAdvancedPlayerWithPattern:pattern error:&perr]; }
    @catch (NSException *e) { self.isEngineRunning = NO; }
    if (!player || perr) {
        NSLog(@"[YTMU-Taptic] player creation failed: %@", perr);
        return;
    }
    player.completionHandler = ^(__unused NSError *err) {};
    self.tapticPlayer = player;
    @try {
        [player startAtTime:CHHapticTimeImmediate error:nil];
        if (offset > 0.1) [player seekToOffset:offset error:nil];
    } @catch (NSException *e) { self.isEngineRunning = NO; }
    self.tapticPaused = NO;
    [self tapticMarkAlignedAtOffset:offset];
}

- (void)tapticPlayVid:(NSString *)vid offset:(double)offset {
    if (vid.length < 5 || self.tapticPreparing) return;
    if (![self.tapticVid isEqualToString:vid]) [self tapticTeardown];
    self.tapticPreparing = YES;
    NSString *theVid = [vid copy];
    double theOffset = MAX(0.0, offset);
    dispatch_async(YTMUTapticConvertQueue(), ^{
        BOOL ok = [self tapticConvertIfNeededForVid:theVid];
        self.tapticPreparing = NO;
        if (!ok) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!YTMU(@"musicHaptics") || !YTMU(@"tapticSpeaker")) return;
            if (self.currentVideoID.length && ![self.currentVideoID isEqualToString:theVid]) return;
            [self startEngineIfNeeded];
            if (!self.engine) return;
            if (self.tapticResourceRegistered && ![self.tapticVid isEqualToString:theVid]) {
                [self.engine unregisterAudioResource:self.tapticResourceID error:nil];
                self.tapticResourceRegistered = NO;
            }
            if (!self.tapticResourceRegistered) {
                NSURL *url = [NSURL fileURLWithPath:[self tapticCAPathForVid:theVid]];
                NSError *rerr = nil;
                CHHapticAudioResourceID rid = [self.engine registerAudioResource:url options:@{} error:&rerr];
                if (rerr) {
                    NSLog(@"[YTMU-Taptic] register failed: %@", rerr);
                    return;
                }
                self.tapticResourceID = rid;
                self.tapticResourceRegistered = YES;
                self.tapticVid = theVid;
                double dur = CMTimeGetSeconds([AVURLAsset URLAssetWithURL:url options:nil].duration);
                if (!isfinite(dur) || dur <= 0.0) {
                    NSLog(@"[YTMU-Taptic] bad caf duration vid=%@", theVid);
                    return;
                }
                self.tapticDuration = dur;
            }
            [self tapticStartAtOffset:theOffset];
            NSLog(@"[YTMU-Taptic] playing vid=%@ offset=%.1f dur=%.1f", theVid, theOffset, self.tapticDuration);
        });
    });
}

- (void)tapticTeardown {
    if (self.tapticPlayer) {
        @try { [self.tapticPlayer stopAtTime:CHHapticTimeImmediate error:nil]; } @catch (NSException *e) { self.isEngineRunning = NO; }
        self.tapticPlayer = nil;
    }
    if (self.tapticResourceRegistered && self.engine) {
        [self.engine unregisterAudioResource:self.tapticResourceID error:nil];
    }
    self.tapticResourceRegistered = NO;
    self.tapticVid = nil;
    self.tapticDuration = 0.0;
    self.tapticPaused = NO;
    self.tapticPreparing = NO;
    self.tapticLiveMode = NO;
    self.chunkPattern = nil;
    self.manualTapticVid = nil;
    self.tapticLiveURL = nil;
    self.tapticLiveChunk = 0;
    self.tapticLiveResourceChunk = -1;
    self.tapticLiveWaitingChunk = NSNotFound;
    self.tapticLiveWaitSince = 0.0;
    @synchronized(self.tapticLiveConverting) {
        [self.tapticLiveConverting removeAllObjects];
    }
}

// Chunk files are cached per vid (<vid>.c<i>.caf); a song switch drops the
// previous song's chunks (the whole-file caf is per vid and stays).
- (void)tapticSweepLiveChunksExcept:(NSString *)vid {
    NSString *dir = [[self tapticCAPathForVid:@"x"] stringByDeletingLastPathComponent];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        if (![name hasSuffix:@".caf"]) continue;
        if ([name hasPrefix:[vid stringByAppendingString:@"."]] ||
            [name rangeOfString:@"^[A-Za-z0-9_-]{11}\\.c[0-9]+\\.caf$" options:NSRegularExpressionSearch].location == NSNotFound) continue;
        [fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:nil];
    }
}

// setNowPlayingInfo fires on every YT playback state change (play / pause /
// seek / song change) and carries PlaybackRate + ElapsedPlaybackTime, so it
// is the one reliable sync signal for the motor copy.
- (void)tapticHandlePlaybackState:(NSDictionary *)info {
    if (![self acceptsTapticWork]) {
        if (self.tapticPlayer || self.tapticLiveMode || self.tapticResourceRegistered) {
            [self tapticTeardown];
            NSLog(@"[YTMU-Taptic] stopped (pref or track changed)");
        }
        return;
    }
    NSNumber *rateValue = info[MPNowPlayingInfoPropertyPlaybackRate];
    if (!rateValue) return;
    double rate = rateValue.doubleValue;
    NSNumber *elapsedValue = info[MPNowPlayingInfoPropertyElapsedPlaybackTime];
    double elapsed = elapsedValue ? elapsedValue.doubleValue : g_currentPlaybackTime;
    NSString *vid = g_currentVideoID ?: self.currentVideoID;
    if (vid.length < 5) return;
    if (rate <= 0.0) {
        self.lastTapticPlaybackTime = g_currentPlaybackTime;
        if (self.tapticLiveMode && !self.tapticPlayer) self.tapticPaused = YES;
        if (self.tapticPlayer && !self.tapticPaused) {
            @try { [self.tapticPlayer pauseAtTime:CHHapticTimeImmediate error:nil]; }
            @catch (NSException *e) { self.isEngineRunning = NO; [self tapticTeardown]; return; }
            self.tapticPaused = YES;
            NSLog(@"[YTMU-Taptic] paused");
        }
        return;
    }
    if (!self.tapticLiveMode || ![self.tapticVid isEqualToString:vid]) {
        [self tapticPlayLiveVid:vid offset:elapsed];
        return;
    }
    if (self.tapticPaused) {
        self.tapticPaused = NO;
        [self tapticRealignTo:elapsed];
        NSLog(@"[YTMU-Taptic] resumed at %.1f", elapsed);
        return;
    }
    if (!self.tapticPlayer) return;
    double expected = self.tapticBaseOffset + (self.engine ? self.engine.currentTime - self.tapticBaseEngineTime : 0.0);
    if (fabs(elapsed - expected) > 1.0) {
        [self tapticRealignTo:elapsed];
        NSLog(@"[YTMU-Taptic] re-aligned to %.1f (expected %.1f)", elapsed, expected);
    }
}

// Belt-and-braces sync from the 40 Hz tick: catches a pause whose
// setNowPlayingInfo never arrived (playback clock frozen) and drift from
// seeks, independently of the audio tap (which never carries raw PCM here).
- (void)tapticMonitorTick {
    if (self.tapticLiveMode && g_currentVideoID.length && ![self.tapticVid isEqualToString:g_currentVideoID]) { [self tapticTeardown]; return; }
    if (self.tapticPaused && self.tapticPlayer && fabs(g_currentPlaybackTime-self.lastTapticPlaybackTime)>0.2) {
        [self tapticRealignTo:MAX(0.,g_currentPlaybackTime)];
    }
    if (self.tapticLiveMode && !self.tapticPlayer) {
        if (self.tapticPaused && fabs(g_currentPlaybackTime-self.lastTapticPlaybackTime)<=0.2) return;
        self.tapticPaused = NO;
        // parked waiting for a chunk conversion -- start it as soon as the
        // file shows up, give up after 8 s
        if (self.tapticLiveWaitingChunk == NSNotFound) return;
        NSString *path = [self tapticLiveChunkPath:self.tapticLiveWaitingChunk vid:self.tapticVid];
        if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
            [self tapticLiveStartChunkAt:MAX(0., g_currentPlaybackTime)];
        } else if ([NSDate timeIntervalSinceReferenceDate] - self.tapticLiveWaitSince > 30.0) {
            YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"Timed out waiting for chunk %ld", (long)self.tapticLiveWaitingChunk]);
            [self tapticTeardown];
        }
        return;
    }
    if (!self.tapticPlayer || self.tapticPaused || !self.engine) return;
    double pt = g_currentPlaybackTime;
    if (fabs(pt - self.lastTapticPlaybackTime) < 0.05) {
        self.tapticFrozenChecks++;
    } else {
        self.tapticFrozenChecks = 0;
        self.lastTapticPlaybackTime = pt;
    }
    if (self.tapticFrozenChecks > 80) { // ~2 s of a frozen clock at 40 Hz
        @try { [self.tapticPlayer pauseAtTime:CHHapticTimeImmediate error:nil]; }
        @catch (NSException *e) { self.isEngineRunning = NO; [self tapticTeardown]; return; }
        self.tapticPaused = YES;
        self.tapticFrozenChecks = 0;
        NSLog(@"[YTMU-Taptic] playback clock froze, paused motor copy");
        return;
    }
    double expected = self.tapticBaseOffset + (self.engine.currentTime - self.tapticBaseEngineTime);
    if (pt > 0 && fabs(pt - expected) > 1.0) [self tapticRealignTo:pt];
}

#pragma mark - Taptic Speaker live mode (streamed songs)
// The song has no local file, but its googlevideo audio URL is already
// captured per vid (Source/Downloading.x transport hooks). A SECOND stream
// of that URL is fed to the motor: ffmpeg opens it with -ss (HTTP range
// seek), converts TAPTIC_LIVE_CHUNK_LEN seconds to mono PCM, the chunk is
// registered as one AudioCustom event and chained to the next while it
// plays. The motor copy therefore lags the song by roughly one conversion.

- (NSString *)tapticLiveChunkPath:(NSInteger)idx vid:(NSString *)vid {
    NSString *dir = [[self tapticCAPathForVid:@"x"] stringByDeletingLastPathComponent];
    return [dir stringByAppendingPathComponent:
            [vid stringByAppendingPathExtension:[NSString stringWithFormat:@"c%ld.caf", (long)idx]]];
}

- (void)tapticLiveEnsureConverting:(NSInteger)idx {
    if (idx < 0 || !self.tapticLiveURL.length) return;
    if (idx == self.tapticLiveResourceChunk) return; // playing from it right now
    @synchronized(self.tapticLiveConverting) {
        if ([self.tapticLiveConverting containsObject:@(idx)]) return;
    }
    NSString *dst = [self tapticLiveChunkPath:idx vid:self.tapticVid];
    if ([[NSFileManager defaultManager] fileExistsAtPath:dst]) return;
    @synchronized(self.tapticLiveConverting) {
        [self.tapticLiveConverting addObject:@(idx)];
    }
    NSString *url = [self.tapticLiveURL copy];
    double seek = idx * TAPTIC_LIVE_CHUNK_LEN;
    dispatch_async(YTMUTapticConvertQueue(), ^{
        [MobileFFmpegConfig resetStatistics];
        NSString *tmp = [dst stringByAppendingString:@".tmp.caf"];
        NSString *cmd = [NSString stringWithFormat:
            @"-y -ss %.2f -i \"%@\" -t %.2f -ac 1 -ar 24000 -c:a pcm_s16le \"%@\"",
             seek, url, TAPTIC_LIVE_CHUNK_LEN, tmp];
        long rc = [MobileFFmpeg execute:cmd];
        NSFileManager *fm = NSFileManager.defaultManager;
        if (!rc && ![fm fileExistsAtPath:dst]) [fm moveItemAtPath:tmp toPath:dst error:nil];
        [fm removeItemAtPath:tmp error:nil];
        @synchronized(self.tapticLiveConverting) {
            [self.tapticLiveConverting removeObject:@(idx)];
        }
        if (rc != 0) dispatch_async(dispatch_get_main_queue(), ^{ YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"Chunk %ld conversion failed rc=%ld", (long)idx, rc]); });
    });
}

- (void)tapticLiveStartChunkAt:(double)offset {
    [self startEngineIfNeeded];
    if (!self.isEngineRunning || !self.tapticLiveMode) { YTMUAudioNote(@"taptic", @"Haptic engine unavailable"); [self tapticTeardown]; return; }
    NSInteger idx = (NSInteger)floor(offset / TAPTIC_LIVE_CHUNK_LEN);
    double intra = offset - idx * TAPTIC_LIVE_CHUNK_LEN;
    NSString *path = [self tapticLiveChunkPath:idx vid:self.tapticVid];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        // Not converted yet: park here and let the 40 Hz tick pick it up.
        self.tapticLiveWaitingChunk = idx;
        if (self.tapticLiveWaitSince == 0.0) self.tapticLiveWaitSince = [NSDate timeIntervalSinceReferenceDate];
        @try { [self.tapticPlayer stopAtTime:CHHapticTimeImmediate error:nil]; } @catch (NSException *e) { self.isEngineRunning = NO; }
        self.tapticPlayer = nil;
        [self tapticLiveEnsureConverting:idx];
        return;
    }
    self.tapticLiveWaitingChunk = NSNotFound;
    self.tapticLiveWaitSince = 0.0;
    @try { [self.tapticPlayer stopAtTime:CHHapticTimeImmediate error:nil]; } @catch (NSException *e) { self.isEngineRunning = NO; }
    self.tapticPlayer = nil;
    if (self.tapticLiveResourceChunk != idx) {
        NSURL *url = [NSURL fileURLWithPath:path];
        NSError *rerr = nil;
        AVAudioFile *file = [[AVAudioFile alloc] initForReading:url error:&rerr];
        NSMutableArray *events = [NSMutableArray array];
        NSMutableArray *curves = [NSMutableArray array];
        if (file && file.length > 0 && file.length <= 11*24000 && file.processingFormat.sampleRate == 24000) {
            AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:(AVAudioFrameCount)file.length];
            if ([file readIntoBuffer:buf error:&rerr] && buf.floatChannelData) {
                const float *pcm = buf.floatChannelData[0];
                // One sustained motor event. Interpolate the gain instead of
                // retriggering the motor for every RMS measurement.
                if (buf.frameLength) [events addObject:[[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous parameters:@[[[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.f]] relativeTime:0 duration:buf.frameLength/24000.]];
                float level = 0;
                NSMutableArray *points = [NSMutableArray array];
                double base = 0;
                // Vitrine-style selectable sources (bass/drums/piano):
                // spectral split of the exact audio being heard, so the
                // motor envelope is sample-synced to playback. Bass =
                // <120Hz, drums = broadband attack, piano = 300Hz-2kHz
                // mid band. Persisted multi-select, default bass+drums.
                NSDictionary *hprefs = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
                BOOL srcBass = hprefs[@"hapticsSourceBass"] ? [hprefs[@"hapticsSourceBass"] boolValue] : YES;
                BOOL srcDrums = hprefs[@"hapticsSourceDrums"] ? [hprefs[@"hapticsSourceDrums"] boolValue] : YES;
                BOOL srcPiano = hprefs[@"hapticsSourcePiano"] ? [hprefs[@"hapticsSourcePiano"] boolValue] : NO;
                if (!srcBass && !srcDrums && !srcPiano) srcBass = srcDrums = YES;
                float lp120 = 0, lp300 = 0, lp2k = 0, dc = 0;
                for (NSUInteger i=0; i<buf.frameLength; i+=960) {
                    NSUInteger n = MIN((NSUInteger)960, buf.frameLength-i);
                    double bassE = 0, drumE = 0, pianoE = 0;
                    for (NSUInteger j=0; j<n; ++j) {
                        float x = pcm[i+j];
                        lp120 += .031f*(x-lp120);
                        dc += .008f*(lp120-dc);
                        lp300 += .077f*(x-lp300);
                        lp2k += .41f*(x-lp2k);
                        float bass = lp120-dc, attack = x-lp120, piano = lp2k-lp300;
                        bassE += bass*bass; drumE += attack*attack; pianoE += piano*piano;
                    }
                    double sum = (srcBass ? 4.0*bassE : 0) + (srcDrums ? drumE : 0) + (srcPiano ? 2.0*pianoE : 0);
                    float target = (float)fmin(1., 2.5*sqrt(sum/n));
                    if (!i) level = target;
                    if (!points.count) {
                        base = i/24000.;
                        [points addObject:[[CHHapticParameterCurveControlPoint alloc] initWithRelativeTime:0 value:level]];
                    }
                    level += (target-level)*(target>level ? 0.72f : 0.40f);
                    [points addObject:[[CHHapticParameterCurveControlPoint alloc] initWithRelativeTime:(i+n)/24000.-base value:level]];
                    if (points.count == 16 || i+n == buf.frameLength) {
                        [curves addObject:[[CHHapticParameterCurve alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl controlPoints:[points copy] relativeTime:base]];
                        [points removeAllObjects];
                    }
                }
            }
        }
        self.chunkPattern = events.count ? [[CHHapticPattern alloc] initWithEvents:events parameterCurves:curves error:&rerr] : nil;
        if (!self.chunkPattern) {
            YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"Chunk %ld envelope unavailable code=%ld", (long)idx, (long)rerr.code]);
            [self tapticTeardown];
            return;
        }
        self.tapticLiveResourceChunk = idx;
        self.tapticDuration = self.chunkPattern.duration;
    }
    CHHapticPattern *pattern = self.chunkPattern;
    if (!pattern) return;
    NSError *perr = nil;
    id<CHHapticAdvancedPatternPlayer> player = nil;
    @try { player = [self.engine createAdvancedPlayerWithPattern:pattern error:&perr]; }
    @catch (NSException *e) { self.isEngineRunning = NO; }
    if (!player || perr) {
        YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"Chunk %ld player failed code=%ld", (long)idx, (long)perr.code]);
        [self tapticTeardown];
        return;
    }
    __weak typeof(self) weakSelf = self;
    __weak id<CHHapticAdvancedPatternPlayer> weakPlayer = player;
    player.completionHandler = ^(__unused NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakPlayer && weakSelf.tapticPlayer == weakPlayer) [weakSelf tapticLiveChunkDidFinish];
        });
    };
    self.tapticPlayer = player;
    BOOL chunkStarted = NO;
    @try {
        chunkStarted = [player startAtTime:CHHapticTimeImmediate error:&perr]
            && (intra <= 0.05 || [player seekToOffset:intra error:&perr]);
    } @catch (NSException *e) { self.isEngineRunning = NO; chunkStarted = NO; }
    if (!chunkStarted) {
        YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"Start/seek failed chunk=%ld offset=%.2f code=%ld", (long)idx, intra, (long)perr.code]);
        [self tapticTeardown]; return;
    }
    if (idx != self.tapticLiveChunk || !self.tapticBaseEngineTime) YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"Motor started chunk=%ld time=%.2f", (long)idx, offset]);
    self.tapticLiveChunk = idx;
    self.tapticPaused = NO;
    [self tapticMarkAlignedAtOffset:offset];
    [self tapticLiveEnsureConverting:idx + 1];
}

- (void)tapticLiveChunkDidFinish {
    if (!self.tapticLiveMode || self.tapticPaused || !self.tapticPlayer) return;
    [self tapticLiveStartChunkAt:(self.tapticLiveChunk + 1) * TAPTIC_LIVE_CHUNK_LEN];
}

- (void)tapticPlayLiveVid:(NSString *)vid offset:(double)offset {
    if (vid.length < 5) return;
    NSString *url = YTMULocalAudioPathForVideoID(vid) ?: YTMUCapturedAudioStreamURL(vid);
    if (!url.length) {
        YTMUAudioNote(@"taptic", @"No downloaded audio or captured stream URL");
        [self tapticTeardown];
        return;
    }
    if (![self.tapticVid isEqualToString:vid]) {
        [self tapticTeardown];
        [self tapticSweepLiveChunksExcept:vid];
    }
    self.tapticLiveURL = url;
    if (!self.tapticLiveConverting) self.tapticLiveConverting = [NSMutableSet set];
    self.tapticLiveMode = YES;
    self.tapticVid = vid;
    self.tapticLiveResourceChunk = -1;
    [self tapticLiveStartChunkAt:MAX(0.0, offset)];
    NSLog(@"[YTMU-Taptic] live motor vid=%@ url ok offset=%.1f", vid, offset);
}

#pragma mark - Server Music Haptics events

- (void)serverHapticsStop {
    if (self.serverHapticsPlayer) {
        @try { [self.serverHapticsPlayer stopAtTime:CHHapticTimeImmediate error:nil]; }
        @catch (NSException *e) { self.isEngineRunning = NO; }
    }
    self.serverHapticsPlayer = nil;
    self.serverHapticsSegment = -1;
    self.serverHapticsPaused = NO;
}

- (void)loadServerEventsForVid:(NSString *)vid {
    if (self.serverHapticsLoading || !vid.length) return;
    NSString *urlString = YTMUSingServerHapticsURL(vid);
    if (!urlString.length) return;
    self.serverHapticsLoading = YES;
    NSURL *url = [NSURL URLWithString:urlString];
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            weakSelf.serverHapticsLoading = NO;
            if (![json isKindOfClass:[NSDictionary class]]) {
                YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"Server haptics events unavailable code=%ld", (long)((NSHTTPURLResponse *)response).statusCode]);
                return;
            }
            if ([weakSelf.serverEventsVid isEqualToString:vid]) {
                weakSelf.serverEvents = json;
                YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"Server haptics ready taps=%lu levels=%lu",
                    (unsigned long)[json[@"taps"] count], (unsigned long)[json[@"levels"] count]]);
            }
        });
    }] resume];
}

- (CHHapticPattern *)serverHapticsPatternForSegment:(NSInteger)segment error:(NSError **)error {
    NSDictionary *events = self.serverEvents;
    double duration = [events[@"duration"] doubleValue];
    double segStart = segment * 10.0;
    double segLen = MIN(10.0, duration - segStart);
    if (segLen <= 0) return nil;
    NSMutableArray *patternEvents = [NSMutableArray arrayWithObject:
        [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
            parameters:@[[[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.f],
                         [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:.2f]]
            relativeTime:0 duration:segLen]];
    for (NSDictionary *tap in events[@"taps"]) {
        double t = [tap[@"t"] doubleValue];
        if (t < segStart || t >= segStart + segLen) continue;
        [patternEvents addObject:[[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticTransient
            parameters:@[[[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:[tap[@"intensity"] floatValue]],
                         [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:[tap[@"sharpness"] floatValue]]]
            relativeTime:t - segStart]];
    }
    NSMutableArray *curves = [NSMutableArray array];
    NSMutableArray *points = [NSMutableArray array];
    double curveBase = segStart;
    for (NSDictionary *level in events[@"levels"]) {
        double t = [level[@"t"] doubleValue];
        if (t < segStart || t >= segStart + segLen) continue;
        if (!points.count) {
            curveBase = t;
            [points addObject:[[CHHapticParameterCurveControlPoint alloc] initWithRelativeTime:0 value:[level[@"level"] floatValue]]];
        }
        [points addObject:[[CHHapticParameterCurveControlPoint alloc] initWithRelativeTime:t - curveBase value:[level[@"level"] floatValue]]];
        if (points.count >= 16) {
            [curves addObject:[[CHHapticParameterCurve alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl controlPoints:[points copy] relativeTime:curveBase - segStart]];
            [points removeAllObjects];
        }
    }
    if (points.count > 1) {
        [curves addObject:[[CHHapticParameterCurve alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl controlPoints:[points copy] relativeTime:curveBase - segStart]];
    }
    return [[CHHapticPattern alloc] initWithEvents:patternEvents parameterCurves:curves error:error];
}

- (void)serverHapticsTick {
    if (!YTMUMusicHapticsServerModeEnabled() || !YTMU(@"musicHaptics") || sTapticABActive
        || [self shouldUseNativeMusicHaptics]) { [self serverHapticsStop]; return; }
    NSString *vid = g_currentVideoID;
    if (!vid.length) { [self serverHapticsStop]; return; }
    if (![vid isEqualToString:self.serverEventsVid]) {
        [self serverHapticsStop];
        self.serverEvents = nil;
        self.serverEventsVid = [vid copy];
        self.serverHapticsLastPos = -1;
        self.serverHapticsLastAdvanceAt = CACurrentMediaTime();
        [self loadServerEventsForVid:vid];
        return;
    }
    if (!self.serverEvents) return;
    double pos = [g_activePlayer respondsToSelector:@selector(currentVideoMediaTime)]
        ? [g_activePlayer currentVideoMediaTime] : g_currentPlaybackTime;
    if (!isfinite(pos) || pos < 0) return;
    double now = CACurrentMediaTime();
    if (fabs(pos - self.serverHapticsLastPos) > 0.03) self.serverHapticsLastAdvanceAt = now;
    self.serverHapticsLastPos = pos;
    NSInteger segment = (NSInteger)floor(pos / 10.0);
    if (segment != self.serverHapticsSegment) {
        [self startEngineIfNeeded];
        if (!self.isEngineRunning) return;
        NSError *error = nil;
        CHHapticPattern *pattern = [self serverHapticsPatternForSegment:segment error:&error];
        if (!pattern) {
            if (segment == 0 || segment % 6 == 0)
                YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"Server haptics segment %ld unavailable code=%ld", (long)segment, (long)error.code]);
            return;
        }
        if (self.tapticLiveMode) [self tapticTeardown];
        @try { [self.serverHapticsPlayer stopAtTime:CHHapticTimeImmediate error:nil]; } @catch (NSException *e) { self.isEngineRunning = NO; }
        id<CHHapticAdvancedPatternPlayer> player = nil;
        @try {
            player = [self.engine createAdvancedPlayerWithPattern:pattern error:&error];
        } @catch (NSException *e) {
            self.isEngineRunning = NO;
            YTMUAudioNote(@"taptic", @"Server haptics player threw (engine stopped?)");
            [self serverHapticsStop];
            return;
        }
        if (!player || error) { YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"Server haptics player failed code=%ld", (long)error.code]); return; }
        player.completionHandler = ^(__unused NSError *ignored) {};
        double intra = pos - segment * 10.0;
        self.serverHapticsPlayer = player;
        self.serverHapticsSegment = segment;
        self.serverHapticsPaused = NO;
        BOOL started = NO;
        @try {
            started = [player startAtTime:CHHapticTimeImmediate error:&error]
                && (intra <= 0.05 || [player seekToOffset:intra error:&error]);
        } @catch (NSException *e) {
            self.isEngineRunning = NO;
            started = NO;
        }
        if (!started) {
            YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"Server haptics start failed segment=%ld code=%ld", (long)segment, (long)error.code]);
            [self serverHapticsStop];
            return;
        }
        if (segment == 0 || segment % 6 == 0)
            YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"Server haptics segment=%ld time=%.2f", (long)segment, pos]);
    } else if (self.serverHapticsPlayer) {
        BOOL paused = (now - self.serverHapticsLastAdvanceAt > 0.35);
        @try {
            if (paused && !self.serverHapticsPaused) {
                [self.serverHapticsPlayer pauseAtTime:CHHapticTimeImmediate error:nil];
                self.serverHapticsPaused = YES;
            } else if (!paused && self.serverHapticsPaused) {
                [self.serverHapticsPlayer resumeAtTime:CHHapticTimeImmediate error:nil];
                self.serverHapticsPaused = NO;
            }
        } @catch (NSException *e) {
            self.isEngineRunning = NO;
            [self serverHapticsStop];
        }
    }
}

@end

// ---- Public functions ----
void YTMUTriggerSyllableHaptic(double durationSec) {
    [[YTMUMusicHapticsManager sharedInstance] triggerSyllableHapticWithDuration:durationSec];
}
void YTMUTriggerBeatHaptic(void) {
    [[YTMUMusicHapticsManager sharedInstance] triggerBeatHaptic];
}
void YTMUUpdateNowPlayingISRC(NSString *isrc) {
    [[YTMUMusicHapticsManager sharedInstance] updateISRC:isrc];
}
BOOL YTMUIsSystemMusicHapticsActive(void) {
    return [[YTMUMusicHapticsManager sharedInstance] isSystemMusicHapticsActive];
}
BOOL YTMUHasSystemHapticTrack(void) {
    return [YTMUMusicHapticsManager sharedInstance].systemHasTrackForCurrentSong;
}
NSString *YTMUCurrentNowPlayingISRC(void) {
    return [YTMUMusicHapticsManager sharedInstance].currentISRC;
}
NSString *YTMUCurrentNowPlayingTitle(void) {
    return [YTMUMusicHapticsManager sharedInstance].currentTitle;
}
float YTMUCurrentAudioLevel(void) {
    // Level for the player spectrum strip: server haptics levels when the
    // server analyzed this track, else the live audio-tap peak (0 when the
    // tap has no writer, so the strip rests flat instead of faking motion).
    YTMUMusicHapticsManager *s = [YTMUMusicHapticsManager sharedInstance];
    NSArray *levels = s.serverEvents[@"levels"];
    if ([levels isKindOfClass:[NSArray class]] && levels.count) {
        double pos = [g_activePlayer respondsToSelector:@selector(currentVideoMediaTime)]
            ? [g_activePlayer currentVideoMediaTime] : g_currentPlaybackTime;
        NSUInteger lo = 0, hi = levels.count;
        while (lo < hi) {
            NSUInteger mid = (lo + hi) / 2;
            if ([levels[mid][@"t"] doubleValue] <= pos) lo = mid + 1; else hi = mid;
        }
        if (lo > 0) return [levels[lo - 1][@"level"] floatValue];
        return 0;
    }
    float peak = YTMUFloatFromBits(atomic_load_explicit(&YTMUAudioPeakBits, memory_order_relaxed));
    return MIN(1.0f, peak * 1.65f);
}
NSString *YTMUCurrentNowPlayingArtist(void) {
    return [YTMUMusicHapticsManager sharedInstance].currentArtist;
}
void YTMUTestHapticPulse(NSInteger intensity) {
    float fi = (intensity == 0) ? 0.40f : ((intensity == 2) ? 1.00f : 0.65f);
    float fs = (intensity == 0) ? 0.45f : ((intensity == 2) ? 1.00f : 0.65f);
    [[YTMUMusicHapticsManager sharedInstance] playTransientWithIntensity:fi sharpness:fs];
}
BOOL YTMUTapticSpeakerPlay(void) {
    if (sTapticABActive) return NO;
    YTMUMusicHapticsManager *s = [YTMUMusicHapticsManager sharedInstance];
    NSString *vid = YTMUResolveCurrentVideoID() ?: g_currentVideoID;
    if (vid.length < 5) { YTMUAudioNote(@"taptic", @"Manual play: missing video ID"); return NO; }
    double off = g_currentPlaybackTime > 0.0 ? g_currentPlaybackTime : 0.0;
    s.stoppedTapticVid = nil;
    YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"Manual play time=%.2f source=%@ hardware=%d", off, YTMULocalAudioPathForVideoID(vid).length ? @"download" : @"stream", [CHHapticEngine capabilitiesForHardware].supportsHaptics]);
    [s tapticPlayLiveVid:vid offset:off];
    if (s.tapticLiveMode) s.manualTapticVid = vid;
    return s.tapticLiveMode;
}
void YTMUTapticSpeakerStop(void) {
    YTMUMusicHapticsManager *s = [YTMUMusicHapticsManager sharedInstance];
    s.stoppedTapticVid = s.tapticVid;
    [s tapticTeardown];
}
BOOL YTMUTapticSpeakerIsActive(void) {
    YTMUMusicHapticsManager *s = [YTMUMusicHapticsManager sharedInstance];
    return s.tapticLiveMode || s.tapticPlayer != nil || s.tapticPreparing;
}

void YTMUTapticRefreshPreferences(void) {
    YTMUMusicHapticsManager *s = [YTMUMusicHapticsManager sharedInstance];
    [s tapticTeardown];
    s.stoppedTapticVid = nil;
    if (YTMU(@"musicHaptics") && YTMU(@"tapticSpeaker")) {
        NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
        if (info) [s tapticHandlePlaybackState:info];
    }
}

// Second stream for Sing. It only prepares the song's audio for the
// separator; it never changes the separation mode, starts playback, or
// shows the Sing control. The unfinished feature stays opt-in.
static BOOL g_ytmuSingStreamActive = NO;
static NSString *g_singVid, *g_singPath;
static NSUInteger g_singRequest;
NSString *YTMUSingPreparedAudio(NSString *videoID) {
    return g_ytmuSingStreamActive && [videoID isEqualToString:g_singVid] ? g_singPath : nil;
}
BOOL YTMUSingStreamIsActive(void) {
    return g_ytmuSingStreamActive;
}
void YTMUSingStreamSetActive(BOOL active) {
    g_ytmuSingStreamActive = active;
    NSUInteger generation = ++g_singRequest;
    g_singPath = nil;
    g_singVid = nil;
    if (!active) {
        YTMUSingPlaybackTick();
        YTMUAudioNote(@"sing", @"Preparation stopped");
        return;
    }
    YTMUMusicHapticsManager *s = [YTMUMusicHapticsManager sharedInstance];
    NSString *vid = YTMUResolveCurrentVideoID() ?: g_currentVideoID;
    if (vid.length < 5) {
        g_ytmuSingStreamActive = NO;
        YTMUAudioNote(@"sing", @"Preparation skipped: no video ID");
        return;
    }
    NSString *base = [[s tapticCAPathForVid:vid] stringByDeletingPathExtension];
    NSString *dst = [base stringByAppendingString:@".sing-keyed.caf"];
    g_singVid = [vid copy];
    if ([[NSFileManager defaultManager] fileExistsAtPath:dst]) {
        g_singPath = dst;
        YTMUAudioNote(@"sing", @"Stereo input ready (cached)");
        return;
    }
    NSString *source = YTMULocalAudioPathForVideoID(vid);
    BOOL streamed = source.length == 0;
    if (streamed) source = YTMUSongAudioURL(vid);
    if (!source.length) {
        g_ytmuSingStreamActive = NO;
        YTMUAudioNote(@"sing", @"Preparation failed: no local file or captured stream");
        return;
    }
    NSString *input = [NSString stringWithFormat:@"\"%@\"", source];
    YTMUAudioNote(@"sing", streamed ? @"Preparing captured stream" : @"Preparing downloaded audio");
    dispatch_async(YTMUTapticConvertQueue(), ^{
        [MobileFFmpegConfig resetStatistics];
        NSString *tmp = [dst stringByAppendingString:@".tmp.caf"];
        NSString *cmd = [NSString stringWithFormat:@"-y -i %@ -vn -ac 2 -ar 44100 -c:a pcm_f32le \"%@\"", input, tmp];
        long rc = [MobileFFmpeg execute:cmd];
        NSFileManager *fm = NSFileManager.defaultManager;
        BOOL ready = rc == 0 && ([fm fileExistsAtPath:dst] || [fm moveItemAtPath:tmp toPath:dst error:nil]);
        [fm removeItemAtPath:tmp error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != g_singRequest) return;
            g_ytmuSingStreamActive = ready;
            g_singPath = ready ? dst : nil;
            YTMUAudioNote(@"sing", [NSString stringWithFormat:@"Stereo input ready=%d rc=%ld", ready, rc]);
        });
    });
}

void YTMUSingPrepareExport(NSString *vid, NSURL *input, void (^completion)(BOOL)) {
    NSString *source = YTMULocalAudioPathForVideoID(vid) ?: YTMUSongAudioURL(vid);
    dispatch_async(YTMUTapticConvertQueue(), ^{
        BOOL ok = source.length && [MobileFFmpeg executeWithArguments:@[@"-xerror", @"-i", source, @"-vn", @"-ac", @"2", @"-ar", @"44100", @"-c:a", @"pcm_f32le", input.path]] == 0;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{ completion(ok); });
    });
}

// ---- Server processing (Sing stems + Music Haptics events) ----
// The phone uploads the downloaded song (or re-downloads the keyed stream
// with ffmpeg, decode-only), polls the job, and stores the signed stem
// URLs locally. Playback of those URLs lives in VocalPlayerProbe.x (Sing)
// and serverHapticsTick above (Music Haptics).
static NSString *const kYTMUSingServerStemsKey = @"YTMUSingServerStems";

static NSDictionary *YTMUProcessingDict(void) {
    NSDictionary *d = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    return [d isKindOfClass:[NSDictionary class]] ? d : @{};
}

BOOL YTMUSingServerModeEnabled(void) {
    return [YTMUProcessingDict()[@"singProcessingServer"] boolValue];
}

BOOL YTMUMusicHapticsServerModeEnabled(void) {
    return [YTMUProcessingDict()[@"musicHapticsProcessingServer"] boolValue];
}

// On-device stem cache: the server keeps nothing after handoff, so the
// phone is the only store. Stems are downloaded once (stream-while-cache:
// AVPlayer reads the growing file through a local file URL) and reused
// forever; the signed remote URLs are only a fallback for a fresh job.
static NSString *YTMUSingServerCacheDir(void) {
    NSString *caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
    NSString *dir = [caches stringByAppendingPathComponent:@"YTMUSingServer"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *YTMUSingServerCachePath(NSString *vid, NSString *stem) {
    return [[YTMUSingServerCacheDir() stringByAppendingPathComponent:vid]
        stringByAppendingPathExtension:[stem stringByAppendingPathExtension:@"m4a"]];
}

static BOOL YTMUSingServerCached(NSString *vid, NSString *stem) {
    NSString *path = YTMUSingServerCachePath(vid, stem);
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    return [attrs[NSFileSize] longLongValue] > 1024;
}

static NSDictionary *YTMUSingServerEntry(NSString *vid) {
    if (!vid.length) return nil;
    NSDictionary *all = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kYTMUSingServerStemsKey];
    NSDictionary *entry = [all isKindOfClass:[NSDictionary class]] ? all[vid] : nil;
    if (![entry isKindOfClass:[NSDictionary class]]) return nil;
    if ([entry[@"expires"] doubleValue] < [[NSDate date] timeIntervalSince1970]) return nil;
    return entry;
}

NSString *YTMUSingServerStemURL(NSString *videoID, NSInteger mode) {
    NSString *stem = (mode == YTMUVocalSeparationModeVocalOnly) ? @"vocals" : @"instrumental";
    if (YTMUSingServerCached(videoID, stem))
        return [NSURL fileURLWithPath:YTMUSingServerCachePath(videoID, stem)].absoluteString;
    NSDictionary *entry = YTMUSingServerEntry(videoID);
    NSString *url = entry[stem];
    return [url isKindOfClass:[NSString class]] && url.length ? url : nil;
}

NSString *YTMUSingServerHapticsURL(NSString *videoID) {
    if (YTMUSingServerCached(videoID, @"haptics"))
        return [NSURL fileURLWithPath:YTMUSingServerCachePath(videoID, @"haptics")].absoluteString;
    NSString *url = YTMUSingServerEntry(videoID)[@"haptics"];
    return [url isKindOfClass:[NSString class]] && url.length ? url : nil;
}

static void YTMUSingServerStore(NSString *vid, NSDictionary *urls, double expires) {
    NSMutableDictionary *all = [[[NSUserDefaults standardUserDefaults] dictionaryForKey:kYTMUSingServerStemsKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *entry = [urls mutableCopy] ?: [NSMutableDictionary dictionary];
    entry[@"expires"] = @(expires);
    all[vid] = entry;
    [[NSUserDefaults standardUserDefaults] setObject:all forKey:kYTMUSingServerStemsKey];
}

// ---- Server prepare state machine ----
// One prepare at a time, whoever asked (settings row, mic button). Extra
// callers for the same song attach as waiters and get the same progress /
// result; a caller for a different song re-runs once the current job ends.
// The live state is readable from any surface so progress and errors are
// never a silent no-op: idle / uploading:NN / queued / processing:NN /
// downloading / ready / failed / disabled (404, server switch off) /
// need_song / need_pairing (no token, or 401/403) / timeout.
static NSString *sSingServerState = @"idle";
static NSString *sSingServerVid;
static BOOL sSingServerBusy;
static NSMutableArray<NSDictionary *> *sSingServerWaiters;

NSString *YTMUSingServerState(void) { return sSingServerState ?: @"idle"; }
NSString *YTMUSingServerStateVideoID(void) { return sSingServerVid; }
BOOL YTMUSingServerBusy(void) { return sSingServerBusy; }

BOOL YTMUSingServerStemsCached(NSString *videoID) {
    return videoID.length == 11
        && YTMUSingServerCached(videoID, @"vocals")
        && YTMUSingServerCached(videoID, @"instrumental");
}

static void YTMUSingServerSetState(NSString *vid, NSString *state) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (vid.length) sSingServerVid = [vid copy];
        sSingServerState = [state copy];
        for (NSDictionary *waiter in [sSingServerWaiters copy]) {
            void (^progress)(NSString *) = (void (^)(NSString *))waiter[@"progress"];
            if (progress && [waiter[@"vid"] isEqualToString:sSingServerVid]) progress(state);
        }
    });
}

// Download both stems + haptics into the on-device cache (the only cache),
// then tell the server it may forget the job -- but only once every stem
// is actually on disk. A failed download keeps the signed URLs usable
// (playback streams them) and keeps the server job alive for a retry;
// telling the server "done" early would delete the only copy.
static void YTMUSingServerDownloadStems(NSString *vid, NSString *token, NSDictionary *urls, void (^done)(BOOL allCached)) {
    NSMutableArray<NSArray<NSString *> *> *todo = [NSMutableArray array];
    for (NSString *stem in @[@"vocals", @"instrumental", @"haptics"]) {
        NSString *urlString = urls[stem];
        if ([urlString isKindOfClass:[NSString class]] && urlString.length && !YTMUSingServerCached(vid, stem))
            [todo addObject:@[stem, urlString]];
    }
    if (!todo.count) { if (done) done(YTMUSingServerStemsCached(vid)); return; }
    __block NSUInteger remaining = todo.count;
    for (NSArray<NSString *> *pair in todo) {
        NSString *stem = pair[0];
        NSURL *url = [NSURL URLWithString:pair[1]];
        NSString *dest = YTMUSingServerCachePath(vid, stem);
        NSString *tmp = [dest stringByAppendingString:@".part"];
        NSURLSessionDownloadTask *task = [[NSURLSession sharedSession] downloadTaskWithURL:url
            completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
                BOOL ok = !error && location && [response isKindOfClass:[NSHTTPURLResponse class]]
                    && ((NSHTTPURLResponse *)response).statusCode < 300
                    && [[NSFileManager defaultManager] moveItemAtPath:location.path toPath:tmp error:nil];
                if (ok) {
                    [[NSFileManager defaultManager] removeItemAtPath:dest error:nil];
                    ok = [[NSFileManager defaultManager] moveItemAtPath:tmp toPath:dest error:nil];
                }
                if (!ok) [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
                dispatch_async(dispatch_get_main_queue(), ^{
                    YTMUAudioNote(@"sing", [NSString stringWithFormat:@"Server stem %@ cached=%d", stem, ok]);
                    if (--remaining > 0) return;
                    BOOL allCached = YTMUSingServerStemsCached(vid);
                    if (allCached) {
                        NSMutableURLRequest *forget = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"%@/api/sing/jobs/%@/done", YTMUApiBase(), vid]]
                                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15];
                        forget.HTTPMethod = @"POST";
                        [forget setValue:token forHTTPHeaderField:@"X-YTMU-Debug-Token"];
                        [[[NSURLSession sharedSession] dataTaskWithRequest:forget completionHandler:^(__unused NSData *d, __unused NSURLResponse *r, __unused NSError *e) {}] resume];
                    } else {
                        YTMUAudioNote(@"sing", @"Server stems not all cached; keeping server job for retry");
                    }
                    if (done) done(allCached);
                });
            }];
        [task resume];
    }
}

static NSString *YTMUSingServerStateForStatus(NSInteger status) {
    if (status == 404) return @"disabled";
    if (status == 401 || status == 403) return @"need_pairing";
    return @"failed";
}

static void YTMUSingServerPoll(NSString *vid, NSString *token, NSUInteger attempts,
                               NSUInteger netFails, void (^finish)(BOOL, NSString *)) {
    NSMutableURLRequest *statusReq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"%@/api/sing/jobs/%@", YTMUApiBase(), vid]]
                                                             cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:30];
    [statusReq setValue:token forHTTPHeaderField:@"X-YTMU-Debug-Token"];
    [[[NSURLSession sharedSession] dataTaskWithRequest:statusReq completionHandler:^(NSData *sdata, NSURLResponse *sresp, NSError *serror) {
        NSInteger status = [sresp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)sresp).statusCode : 0;
        if (status >= 400) {
            // 404 here is the server switch being off (or the job swept);
            // it will never turn ready by polling, so say so at once.
            NSString *state = YTMUSingServerStateForStatus(status);
            YTMUAudioNote(@"sing", [NSString stringWithFormat:@"Server poll status=%ld state=%@", (long)status, state]);
            finish(NO, state);
            return;
        }
        NSDictionary *sjson = sdata ? [NSJSONSerialization JSONObjectWithData:sdata options:0 error:nil] : nil;
        NSString *state = [sjson[@"state"] isKindOfClass:[NSString class]] ? sjson[@"state"] : nil;
        if ([state isEqualToString:@"ready"]) {
            NSDictionary *urls = sjson[@"urls"];
            NSMutableDictionary *absolute = [NSMutableDictionary dictionary];
            for (NSString *key in @[@"vocals", @"instrumental", @"haptics"]) {
                NSString *rel = [urls[key] isKindOfClass:[NSString class]] ? urls[key] : nil;
                if (rel.length) absolute[key] = [rel hasPrefix:@"http"] ? rel : [YTMUApiBase() stringByAppendingString:rel];
            }
            if (!absolute[@"vocals"] || !absolute[@"instrumental"]) {
                YTMUAudioNote(@"sing", @"Server job ready but stem URLs missing");
                finish(NO, @"failed");
                return;
            }
            double expires = [sjson[@"expires_at"] doubleValue] > 0
                ? [sjson[@"expires_at"] doubleValue]
                : [[NSDate date] timeIntervalSince1970] + 3600;
            dispatch_async(dispatch_get_main_queue(), ^{ YTMUSingServerStore(vid, absolute, expires); });
            YTMUAudioNote(@"sing", [NSString stringWithFormat:@"Server job ready vid=%@ duration=%@", vid, sjson[@"duration"]]);
            YTMUSingServerSetState(vid, @"downloading");
            YTMUSingServerDownloadStems(vid, token, absolute, ^(__unused BOOL allCached) {
                // Ready either way: cached stems play from disk, uncached
                // ones stream from the signed URLs until they expire.
                finish(YES, @"ready");
                YTMUSingPlaybackTick();
            });
            return;
        }
        if ([state isEqualToString:@"failed"]) {
            YTMUAudioNote(@"sing", [NSString stringWithFormat:@"Server job failed vid=%@ error=%@", vid, sjson[@"error"] ?: @"unknown"]);
            finish(NO, @"failed");
            return;
        }
        if (attempts > 360) { // ~15 min of polling
            YTMUAudioNote(@"sing", [NSString stringWithFormat:@"Server job timeout vid=%@", vid]);
            finish(NO, @"timeout");
            return;
        }
        if (!state.length) {
            // Network blip or a body we cannot read: retry a few times,
            // then fail honestly instead of spinning on processing:0.
            if (netFails >= 5) {
                YTMUAudioNote(@"sing", [NSString stringWithFormat:@"Server poll unreachable vid=%@ error=%@", vid, serror.localizedDescription]);
                finish(NO, @"failed");
                return;
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                YTMUSingServerPoll(vid, token, attempts + 1, netFails + 1, finish);
            });
            return;
        }
        double progressValue = [sjson[@"progress"] doubleValue];
        if (progressValue > 0 && progressValue <= 1) progressValue *= 100;
        YTMUSingServerSetState(vid, [state isEqualToString:@"queued"] ? @"queued"
            : [NSString stringWithFormat:@"processing:%.0f", MIN(100., MAX(0., progressValue))]);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            YTMUSingServerPoll(vid, token, attempts + 1, 0, finish);
        });
    }] resume];
}

void YTMUSingServerPrepare(void (^progress)(NSString *), void (^completion)(BOOL, NSString *)) {
    NSString *vid = YTMUResolveCurrentVideoID() ?: g_currentVideoID;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (vid.length != 11) {
            YTMUAudioNote(@"sing", @"Server prepare skipped: no video ID");
            sSingServerState = @"need_song";
            if (progress) progress(@"need_song");
            if (completion) completion(NO, @"need_song");
            return;
        }
        // Cache hit: both stems on disk = instant ready, no upload, no
        // pairing needed. One stem only is NOT ready -- the other mode
        // would silently do nothing.
        if (YTMUSingServerStemsCached(vid)) {
            sSingServerVid = [vid copy];
            sSingServerState = @"ready";
            if (progress) progress(@"ready");
            if (completion) completion(YES, @"ready");
            YTMUSingPlaybackTick();
            return;
        }
        if (!sSingServerWaiters) sSingServerWaiters = [NSMutableArray array];
        NSMutableDictionary *waiter = [NSMutableDictionary dictionary];
        waiter[@"vid"] = vid;
        if (progress) waiter[@"progress"] = [progress copy];
        if (completion) waiter[@"completion"] = [completion copy];
        [sSingServerWaiters addObject:waiter];
        if (sSingServerBusy) {
            // Attach to the running job; a different song re-runs after.
            if (progress && [sSingServerVid isEqualToString:vid]) progress(YTMUSingServerState());
            return;
        }
        sSingServerBusy = YES;
        sSingServerVid = [vid copy];
        __block BOOL finished = NO;
        void (^finish)(BOOL, NSString *) = ^(BOOL ready, NSString *detail) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (finished) return;
                finished = YES;
                sSingServerBusy = NO;
                sSingServerState = [detail copy];
                NSArray<NSDictionary *> *waiters = [sSingServerWaiters copy];
                [sSingServerWaiters removeAllObjects];
                NSMutableArray<NSDictionary *> *rerun = [NSMutableArray array];
                for (NSDictionary *w in waiters) {
                    if ([w[@"vid"] isEqualToString:vid]) {
                        void (^p)(NSString *) = (void (^)(NSString *))w[@"progress"];
                        void (^c)(BOOL, NSString *) = (void (^)(BOOL, NSString *))w[@"completion"];
                        if (p) p(detail);
                        if (c) c(ready, detail);
                    } else {
                        [rerun addObject:w];
                    }
                }
                // A tap for another song during this job gets its own run
                // now -- but only if that song is still the current one;
                // otherwise its prepare would upload the wrong track.
                NSString *current = YTMUResolveCurrentVideoID() ?: g_currentVideoID;
                for (NSDictionary *w in rerun) {
                    void (^c)(BOOL, NSString *) = (void (^)(BOOL, NSString *))w[@"completion"];
                    if ([w[@"vid"] isEqualToString:current]) {
                        YTMUSingServerPrepare((void (^)(NSString *))w[@"progress"], c);
                    } else if (c) {
                        c(NO, @"need_song");
                    }
                }
            });
        };
        NSString *token = YTMUDebugDeviceToken();
        if (!token.length) {
            YTMUAudioNote(@"sing", @"Server prepare skipped: device is not paired");
            finish(NO, @"need_pairing");
            return;
        }
        // Signed URLs from an earlier job still valid: just fetch the
        // missing stems, no re-upload.
        NSDictionary *entry = YTMUSingServerEntry(vid);
        if (entry[@"vocals"] && entry[@"instrumental"]) {
            YTMUSingServerSetState(vid, @"downloading");
            YTMUSingServerDownloadStems(vid, token, entry, ^(__unused BOOL allCached) {
                finish(YES, @"ready");
                YTMUSingPlaybackTick();
            });
            return;
        }
        NSString *localPath = YTMULocalAudioPathForVideoID(vid);
        NSString *streamURL = localPath.length ? nil : YTMUSongAudioURL(vid);
        if (!localPath.length && !streamURL.length) {
            YTMUAudioNote(@"sing", @"Server prepare skipped: no downloaded song or captured stream");
            finish(NO, @"need_song");
            return;
        }
        double duration = [g_activePlayer respondsToSelector:@selector(currentVideoTotalMediaTime)]
            ? [g_activePlayer currentVideoTotalMediaTime] : 0;
        YTMUSingServerSetState(vid, @"uploading:0");
        YTMUAudioNote(@"sing", [NSString stringWithFormat:@"Server prepare vid=%@ source=%@", vid,
            localPath.length ? @"download" : @"stream"]);
        dispatch_async(YTMUTapticConvertQueue(), ^{
            // Downloaded file goes up as-is. A captured stream URL is
            // remote, so it is first pulled down and transcoded to AAC
            // on-device (decode+encode only, no separation -- cheap even
            // on the 13 Pro Max); uploading the URL string as a file was
            // the old silent failure.
            NSString *uploadPath = localPath;
            NSString *tempPath = nil;
            if (!uploadPath.length) {
                tempPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                    [NSString stringWithFormat:@"ytmu-sing-%@.m4a", vid]];
                [[NSFileManager defaultManager] removeItemAtPath:tempPath error:nil];
                long rc = [MobileFFmpeg executeWithArguments:@[@"-y", @"-i", streamURL, @"-vn",
                    @"-c:a", @"aac", @"-b:a", @"192k", tempPath]];
                if (rc != 0) {
                    YTMUAudioNote(@"sing", [NSString stringWithFormat:@"Server prepare stream fetch failed rc=%ld", rc]);
                    finish(NO, @"need_song");
                    return;
                }
                uploadPath = tempPath;
            }
            NSData *audio = [NSData dataWithContentsOfFile:uploadPath];
            if (tempPath) [[NSFileManager defaultManager] removeItemAtPath:tempPath error:nil];
            if (audio.length < (NSUInteger)256 * 1024) {
                YTMUAudioNote(@"sing", @"Server prepare skipped: source too small or unreadable");
                finish(NO, @"failed");
                return;
            }
            NSString *ext = uploadPath.pathExtension.length ? [@"." stringByAppendingString:uploadPath.pathExtension] : @".m4a";
            // 3 parallel parts so the transfer runs at ~3x a single stream
            // (the lever on this link is parallel streams, not a codec).
            // Server assembles byte-identically.
            NSString *uploadID = NSUUID.UUID.UUIDString;
            NSUInteger parts = 3;
            NSUInteger partSize = (audio.length + parts - 1) / parts;
            __block NSUInteger remaining = parts;
            __block BOOL partFailed = NO;
            NSLock *lock = [[NSLock alloc] init];
            void (^partDone)(void) = ^{
                [lock lock];
                NSUInteger left = --remaining;
                BOOL failed = partFailed;
                [lock unlock];
                YTMUSingServerSetState(vid, [NSString stringWithFormat:@"uploading:%lu",
                    (unsigned long)((parts - left) * 100 / parts)]);
                if (left > 0 || failed) return;
                NSDictionary *mergeBody = @{@"upload_id": uploadID,
                                            @"filename": [vid stringByAppendingString:ext],
                                            @"total_chunks": @(parts), @"ext": ext,
                                            @"duration": @(duration)};
                NSMutableURLRequest *merge = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"%@/api/sing/jobs/%@/merge", YTMUApiBase(), vid]]
                                                                  cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:120];
                merge.HTTPMethod = @"POST";
                [merge setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
                [merge setValue:token forHTTPHeaderField:@"X-YTMU-Debug-Token"];
                merge.HTTPBody = [NSJSONSerialization dataWithJSONObject:mergeBody options:0 error:nil];
                [[[NSURLSession sharedSession] dataTaskWithRequest:merge completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                    NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
                    if (error || status >= 400) {
                        YTMUAudioNote(@"sing", [NSString stringWithFormat:@"Server prepare merge failed status=%ld error=%@", (long)status, error.localizedDescription]);
                        finish(NO, YTMUSingServerStateForStatus(status));
                        return;
                    }
                    YTMUSingServerSetState(vid, @"queued");
                    YTMUSingServerPoll(vid, token, 0, 0, finish);
                }] resume];
            };
            for (NSUInteger i = 0; i < parts; i++) {
                NSUInteger start = i * partSize;
                NSUInteger len = MIN(partSize, audio.length - start);
                NSData *chunk = [audio subdataWithRange:NSMakeRange(start, len)];
                NSString *boundary = [NSString stringWithFormat:@"YTMU-%@", NSUUID.UUID.UUIDString];
                NSMutableData *body = [NSMutableData data];
                [body appendData:[[NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"upload_id\"\r\n\r\n%@\r\n", boundary, uploadID] dataUsingEncoding:NSUTF8StringEncoding]];
                [body appendData:[[NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"index\"\r\n\r\n%lu\r\n", boundary, (unsigned long)i] dataUsingEncoding:NSUTF8StringEncoding]];
                [body appendData:[[NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"part\"; filename=\"part-%lu\"\r\nContent-Type: application/octet-stream\r\n\r\n", boundary, (unsigned long)i] dataUsingEncoding:NSUTF8StringEncoding]];
                [body appendData:chunk];
                [body appendData:[[NSString stringWithFormat:@"\r\n--%@--\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];
                NSMutableURLRequest *upload = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"%@/api/sing/jobs/%@/part", YTMUApiBase(), vid]]
                                                                    cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:600];
                upload.HTTPMethod = @"POST";
                [upload setValue:[NSString stringWithFormat:@"multipart/form-data; boundary=%@", boundary] forHTTPHeaderField:@"Content-Type"];
                [upload setValue:token forHTTPHeaderField:@"X-YTMU-Debug-Token"];
                upload.HTTPBody = body;
                [[[NSURLSession sharedSession] dataTaskWithRequest:upload completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                    NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
                    (void)data;
                    if (error || status < 200 || status >= 300) {
                        YTMUAudioNote(@"sing", [NSString stringWithFormat:@"Server prepare part %lu failed status=%ld", (unsigned long)i, (long)status]);
                        [lock lock];
                        partFailed = YES;
                        [lock unlock];
                        finish(NO, YTMUSingServerStateForStatus(status));
                        return;
                    }
                    partDone();
                }] resume];
            }
        });
    });
}

// Two passes over the exact same decoded excerpt; no audio events are added.
static CHHapticPattern *YTMUTapticABPattern(NSURL *fileURL, NSError **error) {
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:fileURL error:error];
    if (!file || file.processingFormat.sampleRate != 24000 || file.length < 24000 || file.length > 360000) return nil;
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:(AVAudioFrameCount)file.length];
    if (![file readIntoBuffer:buf error:error] || !buf.floatChannelData) return nil;
    const float *pcm = buf.floatChannelData[0];
    NSMutableArray *events = [NSMutableArray array], *curves = [NSMutableArray array];
    double length = buf.frameLength / 24000.;
    for (NSUInteger pass = 0; pass < 2; pass++) {
        double start = pass ? length+1. : 0.;
        NSMutableArray *points = [NSMutableArray array];
        double base = start;
        float level = 0, low = 0, bass = 0, fast = 0, slow = 0;
        double lastHit = -1;
        for (NSUInteger i = 0; i < buf.frameLength; i += 960) {
            NSUInteger n = MIN((NSUInteger)960, buf.frameLength-i);
            double energy = 0, bassEnergy = 0, attackEnergy = 0;
            for (NSUInteger j = 0; j < n; j++) {
                float x = pcm[i+j];
                low += .031f*(x-low);  // ~120 Hz low pass
                bass += .008f*(low-bass);  // remove DC and subsonic drift
                float band = low-bass, attack = x-low;
                energy += x*x; bassEnergy += band*band; attackEnergy += attack*attack;
            }
            float target = pass ? fminf(.8f, 4.f*sqrt(bassEnergy/n)) : fmin(1.,2.5*sqrt(energy/n));
            if (!i) level = target;
            double t = i/24000.;
            if (!points.count) {
                base = start+t;
                [points addObject:[[CHHapticParameterCurveControlPoint alloc] initWithRelativeTime:0 value:level]];
            }
            level += (target-level)*(target>level ? .72f : .40f);
            [points addObject:[[CHHapticParameterCurveControlPoint alloc] initWithRelativeTime:start+(i+n)/24000.-base value:level]];
            if (points.count == 16 || i+n == buf.frameLength) {
                [curves addObject:[[CHHapticParameterCurve alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl controlPoints:[points copy] relativeTime:base]];
                [points removeAllObjects];
            }
            // Separate low bass from fast broadband onsets; do not fire on
            // every loud block or on the file's initial decoder transient.
            float attack = sqrt(attackEnergy/n);
            fast += .65f*(attack-fast);
            slow += .09f*(attack-slow);
            if (pass && t > .12 && t-lastHit >= .16 && fast > MAX(.018f,1.7f*slow)) {
                lastHit = t;
                [events addObject:[[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticTransient parameters:@[
                    [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:fminf(1.f, .35f+5.f*(fast-slow))],
                    [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:.9f]] relativeTime:start+t]];
            }
            if (i % 240000 == 0) {
                // Core Haptics continuous events are limited to 10 seconds.
                [events addObject:[[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous parameters:@[
                    [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.f],
                    [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:pass ? .2f : .5f]] relativeTime:start+t duration:MIN(10.,length-t)]];
            }
        }
    }
    return [[CHHapticPattern alloc] initWithEvents:events parameterCurves:curves error:error];
}

void YTMUTapticDebugAB(void (^progress)(NSUInteger), void (^completion)(BOOL)) {
    NSString *vid = YTMUResolveCurrentVideoID() ?: g_currentVideoID;
    NSString *source = YTMULocalAudioPathForVideoID(vid);
    YTPlayerViewController *controller = g_activePlayer;
    if (sTapticABPending || !source.length || ![controller respondsToSelector:@selector(currentVideoMediaTime)] ||
        ![controller respondsToSelector:@selector(pause)] || ![controller respondsToSelector:@selector(play)] ||
        ![CHHapticEngine capabilitiesForHardware].supportsHaptics) {
        YTMUAudioNote(@"taptic", @"A/B unavailable: already running, no download, no transport or no haptic hardware");
        completion(NO); return;
    }
    double offset = controller.currentVideoMediaTime;
    double length = [controller respondsToSelector:@selector(currentVideoTotalMediaTime)] ? controller.currentVideoTotalMediaTime : 0.;
    if (!isfinite(offset)) { completion(NO); return; }
    offset = length >= 15. ? MIN(MAX(0.,offset),length-15.) : 0.;
    sTapticABPending = YES;
    dispatch_async(YTMUTapticConvertQueue(), ^{
        NSURL *tmp = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"caf"]];
        int rc = [MobileFFmpeg executeWithArguments:@[@"-ss",[NSString stringWithFormat:@"%.3f",offset],@"-i",source,@"-t",@"15",@"-vn",@"-ac",@"1",@"-ar",@"24000",@"-c:a",@"pcm_f32le",tmp.path]];
        NSError *patternError = nil;
        CHHapticPattern *pattern = rc == 0 ? YTMUTapticABPattern(tmp,&patternError) : nil;
        [[NSFileManager defaultManager] removeItemAtURL:tmp error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            MPNowPlayingInfoCenter *center = MPNowPlayingInfoCenter.defaultCenter;
            NSNumber *rate = center.nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate];
            BOOL (^sameTrack)(void) = ^BOOL{
                return controller == g_activePlayer && [vid isEqualToString:YTMUResolveCurrentVideoID() ?: g_currentVideoID];
            };
            if (!pattern || !rate || !sameTrack() || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
                YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"A/B preparation failed: conversion=%d pattern=%d code=%ld rateKnown=%d sameTrack=%d", rc, pattern != nil, (long)patternError.code, rate != nil, sameTrack()]);
                sTapticABPending = NO; completion(NO); return;
            }
            YTMUMusicHapticsManager *manager = YTMUMusicHapticsManager.sharedInstance;
            NSError *error = nil;
            CHHapticEngine *engine = [[CHHapticEngine alloc] initAndReturnError:&error];
            engine.playsHapticsOnly = YES;
            // Engine must be RUNNING before a player is created on it;
            // creating first throws checkEngineRunning once the engine
            // has stopped (leave/background race).
            id<CHHapticAdvancedPatternPlayer> player = nil;
            @try {
                if ([engine startAndReturnError:&error]) {
                    player = [engine createAdvancedPlayerWithPattern:pattern error:&error];
                }
            } @catch (NSException *e) {
                player = nil;
            }
            if (!player) {
                YTMUAudioNote(@"taptic", [NSString stringWithFormat:@"A/B engine failed code=%ld", (long)error.code]);
                @try { [engine stopWithCompletionHandler:nil]; } @catch (NSException *e) { }
                sTapticABPending = NO; completion(NO); return;
            }
            sTapticABActive = YES;
            [manager tapticTeardown];
            BOOL wasPlaying = rate.doubleValue > 0.;
            if (wasPlaying) [controller pause];
            __block NSTimer *timer = nil;
            __block BOOL finished = NO;
            void (^finish)(BOOL) = ^(BOOL ok){
                if (finished) return;
                finished = YES;
                [timer invalidate]; timer = nil;
                player.completionHandler = ^(__unused NSError *ignored){};
                @try { [player stopAtTime:CHHapticTimeImmediate error:NULL]; } @catch (NSException *e) { }
                @try { [engine stopWithCompletionHandler:nil]; } @catch (NSException *e) { }
                sTapticABActive = NO;
                sTapticABPending = NO;
                NSDictionary *info = center.nowPlayingInfo;
                if (wasPlaying && sameTrack() && [info[MPNowPlayingInfoPropertyPlaybackRate] doubleValue] == 0.) [controller play];
                else if (info) [manager tapticHandlePlaybackState:info];
                YTMUAudioNote(@"taptic", ok ? @"A/B completed" : @"A/B stopped: playback changed or haptics unavailable");
                completion(ok);
            };
            double pauseBy = CACurrentMediaTime()+2.;
            __block double lastPosition = NAN, started = 0.;
            __block BOOL showedB = NO;
            timer = [NSTimer timerWithTimeInterval:.15 repeats:YES block:^(__unused NSTimer *tick){
                double now = CACurrentMediaTime();
                NSNumber *currentRate = center.nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate];
                double position = controller.currentVideoMediaTime;
                if (!sameTrack() || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) { finish(NO); return; }
                if (!started) {
                    if (now >= pauseBy) { finish(NO); return; }
                    BOOL stable = isfinite(position) && fabs(position-lastPosition)<.035;
                    lastPosition = position;
                    if (!currentRate || currentRate.doubleValue != 0. || !stable) return;
                    player.completionHandler = ^(NSError *playError){ dispatch_async(dispatch_get_main_queue(), ^{ finish(playError == nil); }); };
                    BOOL abStarted = NO;
                    @try { abStarted = [player startAtTime:CHHapticTimeImmediate error:NULL]; }
                    @catch (NSException *e) { abStarted = NO; }
                    if (!abStarted) { finish(NO); return; }
                    started = now; progress(1);
                } else if (!currentRate || currentRate.doubleValue != 0. || fabs(position-lastPosition)>.12 || now-started > pattern.duration+1.) {
                    finish(NO);
                } else if (!showedB && now-started >= (pattern.duration+1.)/2.) {
                    showedB = YES; progress(2);
                }
            }];
            [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
        });
    });
}

// ---- Hook: intercept every setNowPlayingInfo: call ----
%hook MPNowPlayingInfoCenter
- (void)setNowPlayingInfo:(NSDictionary *)nowPlayingInfo {
    if (!nowPlayingInfo) {
        %orig(nil);
        return;
    }

    NSString *title  = nowPlayingInfo[@"title"]  ?: nowPlayingInfo[@"MPMediaItemPropertyTitle"];
    NSString *artist = nowPlayingInfo[@"artist"] ?: nowPlayingInfo[@"MPMediaItemPropertyArtist"];
    NSString *videoID = YTMUResolveCurrentVideoID();
    NSString *existing = nowPlayingInfo[@"MPNowPlayingInfoPropertyInternationalStandardRecordingCode"];
    NSDictionary *infoToSend = nowPlayingInfo;
    __block NSString *trackKey = nil;

    if (title.length && artist.length) {
        YTMUMusicHapticsManager *mgr = [YTMUMusicHapticsManager sharedInstance];
        trackKey = YTMUISRCTrackKey(title, artist, videoID);
        BOOL audioTrackChanged = ![mgr.currentTitle isEqualToString:title] || ![mgr.currentArtist isEqualToString:artist];
        BOOL playbackISRCChanged = ![mgr.lastISRCTrackKey isEqualToString:trackKey] || ![mgr.currentISRC isEqualToString:existing];
        if (audioTrackChanged) {
            mgr.audioTapReadable = NO;
            mgr.lastAudioOnsetSequence = atomic_load_explicit(&YTMUAudioOnsetSequence, memory_order_relaxed);
        }
        mgr.currentLookupKey = trackKey;
        if (existing.length && mgr.lastISRCTrackKey.length &&
            ![mgr.lastISRCTrackKey isEqualToString:trackKey] &&
            [existing isEqualToString:mgr.currentISRC]) {
            // The prior song's ISRC can survive if the player copies its info dictionary.
            existing = nil;
            NSMutableDictionary *clean = [nowPlayingInfo mutableCopy];
            [clean removeObjectForKey:@"MPNowPlayingInfoPropertyInternationalStandardRecordingCode"];
            infoToSend = clean;
        }
        if (mgr.lastQueriedKey.length && ![mgr.lastQueriedKey isEqualToString:trackKey]) {
            // Never attach the previous song's ISRC while this track is being resolved.
            mgr.currentISRC = nil;
            mgr.systemHasTrackForCurrentSong = NO;
        }
        mgr.currentTitle = title;
        mgr.currentArtist = artist;
        mgr.currentVideoID = videoID ?: @"";
        if (existing.length) {
            // Prefer an ISRC if the playback service supplied one; otherwise
            // resolve by YouTube ID via the server and then MusicBrainz.
            mgr.lastQueriedKey = trackKey;
            mgr.pendingISRCRequest = nil;
            mgr.isrcSource = @"Playback metadata";
            mgr.isrcLookupState = @"Playback ISRC available";
            [mgr updateISRC:existing];
            mgr.lastISRCTrackKey = trackKey;
            if (playbackISRCChanged) {
                YTMULogISRC([NSString stringWithFormat:@"Playback supplied ISRC videoID=%@ ISRC=%@",
                             videoID.length ? videoID : @"(none)", existing]);
                YTMUReportISRCStatus(videoID, title, artist, @"playback", @"playback ISRC available", existing);
            }
        } else {
            [mgr scheduleISRCLookupForTitle:title artist:artist videoID:videoID];
        }
    }

    // Taptic Speaker sync: rate + elapsed drive the motor copy's play /
    // pause / seek alignment. Runs before the ISRC paths -- it only reads
    // the dict and never touches infoToSend.
    if ([NSThread isMainThread]) [[YTMUMusicHapticsManager sharedInstance] tapticHandlePlaybackState:nowPlayingInfo];
    else dispatch_async(dispatch_get_main_queue(), ^{ [[YTMUMusicHapticsManager sharedInstance] tapticHandlePlaybackState:nowPlayingInfo]; });

    YTMUMusicHapticsManager *isrcMgr = [YTMUMusicHapticsManager sharedInstance];
    NSString *isrc = isrcMgr.currentISRC;

    // Inject our own resolved ISRC only while it belongs to the track this
    // call publishes. lastISRCTrackKey names the track the last ISRC was
    // injected FOR and is deliberately NOT reset when currentISRC is cleared
    // above on a song change -- it still names the previous song there, which
    // is what keeps a residual currentISRC out of the system now-playing dict
    // until the new track's lookup resolves and updateISRC re-stamps it.
    if (isrc.length && trackKey.length && [isrcMgr.lastISRCTrackKey isEqualToString:trackKey] && !existing.length) {
        NSMutableDictionary *mut = [infoToSend mutableCopy];
        mut[@"MPNowPlayingInfoPropertyInternationalStandardRecordingCode"] = isrc;
        %orig(mut);
        return;
    }

    if (existing.length) {
        [[YTMUMusicHapticsManager sharedInstance] updateISRC:existing];
    }

    %orig(infoToSend);
}
%end

%ctor {
    mach_timebase_info(&YTMUHostTimebase);
    %init;
}
