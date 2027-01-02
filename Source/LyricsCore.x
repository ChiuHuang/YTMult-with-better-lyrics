#import "LyricsShared.h"
#import <CommonCrypto/CommonDigest.h>
#import <objc/message.h>
#ifndef TWEAK_BUILD
#define TWEAK_BUILD 0
#endif

BOOL _safe_cache_component(NSString *s);
BOOL YTMUAppSettingBool(NSString *key, BOOL dflt);
void YTMUAutoSyncIfDue(void);
// Forward decl for the remote gate; declared for the .xm files in
// YTMULiquidGlassPreferences.h, and defined below.
BOOL YTMULGServerAllows(NSString *key);

// Every accessor the queue walk below probes. They are declared, not
// implemented: the category exists so the direct calls compile, and each one is
// only ever reached behind respondsToSelector + @try, so a name that the app
// does not implement just reads as "not found".
@interface NSObject (YTMUQueuePrecache)
- (NSArray *)upNextItems;
- (NSArray *)queueItems;
- (NSArray *)nextItems;
- (NSArray *)items;
- (NSString *)videoId;
- (NSString *)contentVideoId;
- (id)queueController;
- (id)queueStore;
- (id)queue;
- (id)watchNextResponse;
- (id)upNextResponse;
- (id)response;
- (id)queueModel;
@end

double g_currentPlaybackTime = 0.0;
NSString *g_currentVideoID = nil;
__weak YTPlayerViewController *g_activePlayer = nil;
__weak UIViewController *g_activeNowPlayingVC = nil;
NSMutableDictionary *g_lyricsCache = nil;
NSString *g_globalLoadingVideoID = nil;
BOOL g_globalLoadingInFlight = NO;
NSDate *g_loadingSince = nil;
__weak id g_activeEngagementPanelContainer = nil;

// ============================================================
// Provider lyrics held in RAM on the device
// ============================================================
// Every provider a song's full fetch raced is kept here, in memory, keyed by
// video id then provider name. Nothing here is ever written to disk: the only
// provider lyrics that get cached are the ones the user actually selects
// (YTMULyricsCacheSave, called from the select path). Bounded LRU so a long
// listening session cannot grow without limit; the next song re-fills.
NSMutableDictionary *g_providerLyricsRAM = nil;  // vid -> {provider: lyrics}
static NSMutableArray *g_providerRAMOrder = nil; // vids, oldest first
static const NSUInteger YTMU_PROVIDER_RAM_VIDEOS = 8;

static void ytmu_providerRAMInit(void) {
    if (!g_providerLyricsRAM) g_providerLyricsRAM = [NSMutableDictionary dictionary];
    if (!g_providerRAMOrder) g_providerRAMOrder = [NSMutableArray array];
}

void YTMUProviderLyricsStore(NSString *videoID, NSArray *entries) {
    if (!videoID.length || ![entries isKindOfClass:[NSArray class]] || entries.count == 0) return;
    ytmu_providerRAMInit();
    NSMutableDictionary *byProvider = [NSMutableDictionary dictionary];
    for (NSDictionary *e in entries) {
        if (![e isKindOfClass:[NSDictionary class]]) continue;
        NSString *prov = e[@"provider"];
        NSArray *lyrics = e[@"lyrics"];
        if (![prov isKindOfClass:[NSString class]] || !prov.length) continue;
        if (![lyrics isKindOfClass:[NSArray class]] || lyrics.count == 0) continue;
        byProvider[prov] = lyrics;
    }
    if (byProvider.count == 0) return;
    g_providerLyricsRAM[videoID] = byProvider;
    [g_providerRAMOrder removeObject:videoID];
    [g_providerRAMOrder addObject:videoID];
    while (g_providerRAMOrder.count > YTMU_PROVIDER_RAM_VIDEOS) {
        NSString *old = g_providerRAMOrder.firstObject;
        [g_providerRAMOrder removeObjectAtIndex:0];
        if (old.length) [g_providerLyricsRAM removeObjectForKey:old];
    }
}

NSArray *YTMUProviderLyricsForProvider(NSString *videoID, NSString *provider) {
    if (!videoID.length || !provider.length) return nil;
    NSDictionary *byProvider = g_providerLyricsRAM[videoID];
    NSArray *lyrics = byProvider[provider];
    return [lyrics isKindOfClass:[NSArray class]] ? lyrics : nil;
}

NSUInteger YTMUProviderLyricsCount(NSString *videoID) {
    return [g_providerLyricsRAM[videoID] count];
}
NSArray *YTMUProviderNamesForVideo(NSString *videoID) {
    NSDictionary *byProvider = g_providerLyricsRAM[videoID];
    if (![byProvider isKindOfClass:[NSDictionary class]]) return @[];
    return [byProvider.allKeys sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
}

void YTMUProviderLyricsDrop(NSString *videoID) {
    if (!videoID.length) return;
    [g_providerLyricsRAM removeObjectForKey:videoID];
    [g_providerRAMOrder removeObject:videoID];
}

void YTMUReleaseGlobalFetch(void) {
    g_globalLoadingInFlight = NO;
    g_globalLoadingVideoID = nil;
    g_loadingSince = nil;
}

BOOL YTMULyricsPreference(NSString *key, BOOL fallback) {
    NSDictionary *settings = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    id value = settings[key];
    return value ? [value boolValue] : fallback;
}

// Frame rate for OUR motion (the lyrics tick, the scrubber interpolation):
// 60 or 120, default 120. Stored as the segmented index (0=60, 1=120), and an
// absent key is the default, NOT 60.
NSInteger YTMUAnimFrameRate(void) {
    NSDictionary *settings = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    id value = settings[@"animFrameRate"];
    return (value && [value integerValue] == 0) ? 60 : 120;
}
// Central gate for every device->server debug upload (log POSTs, DEBUG_
// pings, screenshot dumps). Default OFF on all three inputs: the local
// master toggle, the log-level segment, and the server remote switch.
BOOL YTMUDebugUploadAllowed(NSString *level) {
    if (!YTMULyricsPreference(@"sendDebugLogsToServer", NO)) return NO;
    if (!YTMUAppSettingBool(@"upload_logs", YES)) return NO;
    NSDictionary *settings = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    NSInteger cfg = MIN(MAX([settings[@"debugLogLevel"] integerValue], 0), 2);
    if (cfg <= 0) return NO;
    if (cfg == 1) {
        NSString *low = [[NSString stringWithFormat:@"%@", level ?: @""] lowercaseString];
        return [low containsString:@"error"] || [low containsString:@"fail"] || [low containsString:@"warn"];
    }
    return YES;
}

static NSString *YTMULyricsOffsetKey(NSString *videoID) {
    return [NSString stringWithFormat:@"lyricsTimingOffset_%@", videoID];
}
// Automatic shift for a video whose head is a skipped non-music intro
// (SponsorBlock music_offtopic at 0). Kept in its own key so a manual
// nudge never eats it, unskip can drop it, and the settings field can
// show both numbers separately.
static NSString *YTMULyricsSponsorOffsetKey(NSString *videoID) {
    return [NSString stringWithFormat:@"lyricsSponsorOffset_%@", videoID];
}
// Per-tick callers (30fps lyric loop) must not deserialize NSUserDefaults
// every frame: cache the value per video, invalidate on set.
static NSString *g_offsetVideoID = nil;
static double g_offsetValue = 0.0;
static void YTMULyricsOffsetCacheDrop(void) {
    g_offsetVideoID = nil;
    g_offsetValue = 0.0;
}
static void YTMULyricsOffsetStore(NSString *key, double value) {
    NSMutableDictionary *d = [[[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"] mutableCopy];
    if (!d) d = [NSMutableDictionary dictionary];
    if (value == 0.0) [d removeObjectForKey:key];
    else d[key] = @(value);
    [[NSUserDefaults standardUserDefaults] setObject:d forKey:@"YTMUltimate"];
    YTMULyricsOffsetCacheDrop();
}
double YTMULyricsManualOffsetForVideoID(NSString *videoID) {
    if (!videoID.length) return 0.0;
    NSDictionary *settings = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    return [settings[YTMULyricsOffsetKey(videoID)] doubleValue];
}
double YTMULyricsSponsorOffsetForVideoID(NSString *videoID) {
    if (!videoID.length) return 0.0;
    NSDictionary *settings = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    return [settings[YTMULyricsSponsorOffsetKey(videoID)] doubleValue];
}
// Total the lyric loop applies: playback time + manual + intro skip.
double YTMULyricsOffsetForVideoID(NSString *videoID) {
    if (!videoID.length) return 0.0;
    if (g_offsetVideoID && [videoID isEqualToString:g_offsetVideoID]) return g_offsetValue;
    NSDictionary *settings = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    double v = [settings[YTMULyricsOffsetKey(videoID)] doubleValue]
             + [settings[YTMULyricsSponsorOffsetKey(videoID)] doubleValue];
    g_offsetVideoID = [videoID copy];
    g_offsetValue = v;
    return v;
}
void YTMULyricsSetOffsetForVideoID(NSString *videoID, double offset) {
    if (!videoID.length) return;
    if (offset > 30.0) offset = 30.0;
    if (offset < -30.0) offset = -30.0;
    YTMULyricsOffsetStore(YTMULyricsOffsetKey(videoID), offset);
}
void YTMULyricsSetSponsorOffsetForVideoID(NSString *videoID, double offset) {
    if (!videoID.length) return;
    if (offset > 0.0) offset = 0.0;
    if (offset < -900.0) offset = -900.0;
    YTMULyricsOffsetStore(YTMULyricsSponsorOffsetKey(videoID), offset);
}

NSString *YTMUApiBase(void) {
    NSDictionary *settings = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    NSString *base = settings[@"lyricsApiEndpoint"];
    if (![base isKindOfClass:[NSString class]] || !base.length) return @"https://ytmtranslate.chiuhuang.dev";
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    return base;
}
// The translate-target language. "auto" (or unset) follows the DEVICE
// language: BCP-47 preferred language mapped onto what the server
// understands (zh-*-Hant / TW / HK -> zh-TW, other zh -> zh-CN, otherwise
// the bare language code, which the server accepts verbatim). The old
// behaviour pinned a hardcoded zh-TW even on a Japanese device.
NSString *YTMUTargetLang(void) {
    NSDictionary *settings = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    NSString *lang = settings[@"lyricsTargetLang"];
    if ([lang isKindOfClass:[NSString class]] && lang.length &&
        ![lang isEqualToString:@"auto"]) return lang;
    // Device resolution is process-stable: iOS restarts the app when the
    // system language changes, so a memo costs nothing.
    static NSString *deviceLang;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bcp = [NSLocale preferredLanguages].firstObject ?: @"";
        NSArray *parts = [bcp componentsSeparatedByString:@"-"];
        if (parts.count && [parts[0] isEqualToString:@"zh"]) {
            deviceLang = ([bcp containsString:@"Hant"] ||
                          [bcp containsString:@"-TW"] ||
                          [bcp containsString:@"-HK"]) ? @"zh-TW" : @"zh-CN";
        } else if (parts.count > 1 && ((NSString *)parts[0]).length) {
            deviceLang = parts[0];
        } else {
            deviceLang = bcp.length ? bcp : @"zh-TW";
        }
    });
    return deviceLang ?: @"zh-TW";
}
NSString *YTMUAutoZhParam(void) {
    NSDictionary *settings = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    id value = settings[@"lyricsAutoZhConvert"];
    BOOL enabled = value ? [value boolValue] : YES;
    return enabled ? @"&az=1" : @"";
}
NSString *YTMUUrlEncode(NSString *s) {
    return [s stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]] ?: s;
}

// ------------------------------------------------------------
// Streaming translation + typewriter reveal settings
// ------------------------------------------------------------
// The lyric tick reads the reveal speed every frame, so the value is cached
// instead of deserializing NSUserDefaults 60-120 times a second. The settings
// page writes the pref and calls YTMUTypewriterCPSSet() to drop the cache.
static double s_typewriterCPS = 30.0;
static BOOL s_typewriterCPSLoaded = NO;
static const double YTMU_TYPEWRITER_CPS_DEFAULT = 30.0;
static const double YTMU_TYPEWRITER_CPS_MAX = 400.0;

double YTMUTypewriterCPS(void) {
    if (!s_typewriterCPSLoaded) {
        NSDictionary *settings = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
        id v = settings[@"lyricsTypewriterCPS"];
        double cps = v ? [v doubleValue] : YTMU_TYPEWRITER_CPS_DEFAULT;
        if (cps < 0) cps = 0;
        if (cps > YTMU_TYPEWRITER_CPS_MAX) cps = YTMU_TYPEWRITER_CPS_MAX;
        s_typewriterCPS = cps;
        s_typewriterCPSLoaded = YES;
    }
    return s_typewriterCPS;
}
void YTMUTypewriterCPSSet(double cps) {
    if (cps < 0) cps = 0;
    if (cps > YTMU_TYPEWRITER_CPS_MAX) cps = YTMU_TYPEWRITER_CPS_MAX;
    s_typewriterCPS = cps;
    s_typewriterCPSLoaded = YES;
}
// Streamed translation (server pushes each translated line as the model
// writes it). Read only when a fetch starts, so no cache needed.
BOOL YTMULyricsStreamTranslateEnabled(void) {
    return YTMULyricsPreference(@"lyricsStreamTranslate", YES);
}
BOOL YTMUTranslateOffForSong(NSString *videoID) {
    if (!videoID.length) return NO;
    NSDictionary *settings = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    NSArray *off = settings[@"lyricsTranslateOffSongs"];
    return [off isKindOfClass:[NSArray class]] && [off containsObject:videoID];
}
void YTMUSetTranslateOffForSong(NSString *videoID, BOOL off) {
    if (!videoID.length) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *settings = [[ud dictionaryForKey:@"YTMUltimate"] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableArray *list = [settings[@"lyricsTranslateOffSongs"] isKindOfClass:[NSArray class]]
        ? [settings[@"lyricsTranslateOffSongs"] mutableCopy] : [NSMutableArray array];
    [list removeObject:videoID];
    if (off) [list addObject:videoID];
    if (list.count > 500) [list removeObjectsInRange:NSMakeRange(0, list.count - 500)];
    settings[@"lyricsTranslateOffSongs"] = list;
    [ud setObject:settings forKey:@"YTMUltimate"];
}
// Script-based same-language test: Han-majority with no kana/hangul is
// Chinese; kana is Japanese; hangul is Korean; Latin-majority matches a
// Latin target. Already-target lyrics must show originals, never a
// paraphrase "translation" of themselves.
BOOL YTMULyricsTextSameLanguageAsTarget(NSString *sample) {
    if (sample.length < 8) return NO;
    NSUInteger han=0,kana=0,hangul=0,latin=0;
    for (NSUInteger i=0;i<sample.length;i++) {
        unichar c=[sample characterAtIndex:i];
        if (c>=0x4E00&&c<=0x9FFF) han++;
        else if ((c>=0x3040&&c<=0x31FF)||(c>=0xFF66&&c<=0xFF9F)) kana++;
        else if (c>=0xAC00&&c<=0xD7AF) hangul++;
        else if ((c>='A'&&c<='Z')||(c>='a'&&c<='z')) latin++;
    }
    NSString *lang=YTMUTargetLang();
    if ([lang hasPrefix:@"zh"]) return han>0 && kana==0 && hangul==0 && han>=latin;
    if ([lang hasPrefix:@"ja"]) return kana>0;
    if ([lang hasPrefix:@"ko"]) return hangul>0;
    return latin>0 && han==0 && kana==0 && hangul==0;
}

// ---------------------------------------------------------------------------
// Server remote config (GET /api/app/settings)
// ---------------------------------------------------------------------------
// The map is read on a HOT path: YTMULGServerAllows runs on every layout pass
// of ~40 hooked classes (per chip while Home scrolls, per pivot-bar item), and
// both NSUserDefaults lookups deserialize a plist-backed dictionary each time.
// So both are cached behind one pointer-free memo, invalidated explicitly when
// a fetch lands or the user flips the opt-out. Same pattern as
// YTMUTypewriterCPS, which is the existing precedent.
static NSDictionary *g_appSettingsCache = nil;

// The opt-out is a LOCAL pref on purpose: the user is the one who gets to
// decide the server cannot change their UI. Reading it from remote config
// would mean turning it off could only ever be done remotely, i.e. never by
// the person who wants it.
static BOOL YTMURemoteControlAllowed(void) {
    return YTMULyricsPreference(@"allowServerFeatureControl", YES);
}

NSDictionary *YTMUAppSettings(void) {
    if (g_appSettingsCache) return g_appSettingsCache;
    NSDictionary *cached = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUAppSettings"];
    g_appSettingsCache = [cached isKindOfClass:[NSDictionary class]] ? cached : @{};
    return g_appSettingsCache;
}

void YTMUAppSettingsInvalidateCache(void) {
    g_appSettingsCache = nil;
}

BOOL YTMUAppSettingBool(NSString *key, BOOL dflt) {
    id v = YTMUAppSettings()[key];
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    if ([v isKindOfClass:[NSString class]]) {
        if ([v caseInsensitiveCompare:@"true"] == NSOrderedSame || [v isEqualToString:@"1"]) return YES;
        if ([v caseInsensitiveCompare:@"false"] == NSOrderedSame || [v isEqualToString:@"0"]) return NO;
    }
    return dflt;
}

// Remote gate for every Liquid Glass feature, and the ONLY remote read that
// can turn a user-visible feature off. Five guards, in order:
//   1. allowServerFeatureControl -- the user's own local opt-out, a hard
//      ceiling on remote power. Local on purpose: a user who wants the server
//      out of their UI must not need the server's permission.
//   2. ui.remote_control          -- the server's own master switch. Off means
//      "I am not using remote control", so every kill switch below goes inert.
//   3. ui.tweak                   -- the whole glass stack, both generations,
//      the remote twin of the tweak's own on/off row. Checked before the
//      blanket so a targeted kill does not have to name eighteen surfaces.
//   4. ui.liquid_glass            -- kill every V2 surface at once.
//   5. ui.<key>                   -- one surface.
// Every step fails OPEN (default YES), so an unreachable, empty or partially
// written server leaves the tweak behaving exactly as if this code were gone.
//
// key == nil is the stack-master probe (guard 3 only) and is what
// YTMULGTweakEnabled() in YTMULiquidGlassPreferences.h calls. It must stay a
// distinct shape: building "ui." + "" would look up a key that does not exist
// and read as "on", which is harmless, but the nil case is the contract.
BOOL YTMULGServerAllows(NSString *key) {
    if (!YTMURemoteControlAllowed()) return YES;
    if (!YTMUAppSettingBool(@"ui.remote_control", YES)) return YES;
    if (!YTMUAppSettingBool(@"ui.tweak", YES)) return NO;
    if (!YTMUAppSettingBool(@"ui.liquid_glass", YES)) return NO;
    if (!key.length) return YES;
    return YTMUAppSettingBool([@"ui." stringByAppendingString:key], YES);
}

// Fetch the remote config, including the per-build kill switches.
//
// Two things changed here and both are about the switch being useful at all:
//   * the interval was 24h, so a kill switch you flipped took up to a day to
//     land. It is now 15 minutes, which is still nothing per device (a phone
//     that is open for an hour makes four calls) and bounded by the fact that
//     this only runs on foreground/active.
//   * the call carries ?sha=<TWEAK_GIT_COMMIT>, which is what makes the kill
//     switch TARGETED: the server resolves build-selector rules against that
//     sha (server/kill_switch.py) and returns a map that is already resolved
//     for this device. Nothing is evaluated here.
//
// The response also carries a `rev` digest of the map. It is echoed back as
// ?rev= on the next poll, so the common case -- nothing changed since last
// time -- is answered with a few dozen bytes and no NSUserDefaults write at
// all. That is what makes the 15-minute interval affordable.
void YTMUFetchAppSettings(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSTimeInterval last = [ud doubleForKey:@"YTMUAppSettingsFetchedAt"];
    if (last > 0 && [[NSDate date] timeIntervalSince1970] - last < 15.0 * 60.0) return;
    NSString *rev = [ud stringForKey:@"YTMUAppSettingsRev"];
    NSString *urlStr = [NSString stringWithFormat:@"%@/api/app/settings?sha=%@&v=%@%@",
                        YTMUApiBase(),
                        YTMUUrlEncode(@TWEAK_GIT_COMMIT),
                        YTMUUrlEncode(@OS_STRINGIFY(TWEAK_VERSION)),
                        rev.length ? [NSString stringWithFormat:@"&rev=%@", YTMUUrlEncode(rev)] : @""];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return;
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *res, NSError *err) {
        if (err || !data) return;
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![json isKindOfClass:[NSDictionary class]]) return;
        NSUserDefaults *ud2 = [NSUserDefaults standardUserDefaults];
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if ([json[@"unchanged"] boolValue]) {
            // Same map we already hold. Just move the gate forward, or the
            // 15-minute check below never lets another poll through.
            [ud2 setDouble:now forKey:@"YTMUAppSettingsFetchedAt"];
            return;
        }
        NSDictionary *s = json[@"settings"];
        if (![s isKindOfClass:[NSDictionary class]]) return;
        [ud2 setObject:s forKey:@"YTMUAppSettings"];
        NSString *newRev = [json[@"rev"] isKindOfClass:[NSString class]] ? json[@"rev"] : nil;
        if (newRev.length) [ud2 setObject:newRev forKey:@"YTMUAppSettingsRev"];
        else [ud2 removeObjectForKey:@"YTMUAppSettingsRev"];
        [ud2 setDouble:now forKey:@"YTMUAppSettingsFetchedAt"];
        // A remote flip (a kill switch) has to take effect now, not at the next
        // launch: nothing else re-reads the map, and the layout gates are the
        // only consumers.
        YTMUAppSettingsInvalidateCache();
        NSArray *hits = json[@"kill"];
        if ([hits isKindOfClass:[NSArray class]] && hits.count) {
            sendDebugLog([NSString stringWithFormat:@"kill switch active for this build (%@): %@",
                          @TWEAK_GIT_COMMIT, [hits componentsJoinedByString:@","]]);
        }
    }] resume];
}

NSString *YTMULyricsTier(NSArray *lyrics) {
    for (NSDictionary *l in lyrics) {
        if (l[@"wordSynced"] && [l[@"parts"] count] > 1) return @"wbw";
    }
    for (NSDictionary *l in lyrics) {
        if ([l[@"time"] doubleValue] > 0.0) return @"line";
    }
    return @"raw";
}

void sendDebugLog(NSString *msg) {
    NSString *full = msg;
    if (g_currentVideoID) {
        full = [NSString stringWithFormat:@"%@ [v=%@ t=%.1f]", msg, g_currentVideoID, g_currentPlaybackTime];
    }
    NSLog(@"[YTMU] %@", full);
    if (!YTMUDebugUploadAllowed(@"info")) return;
    NSString *encodedMsg = YTMUUrlEncode(full);
    NSString *serverURL = [NSString stringWithFormat:@"%@/api/lyrics?v=DEBUG_%@", YTMUApiBase(), encodedMsg];
    [[[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:serverURL]] resume];
}
void __attribute__((unused)) sendDebugLogWithPayload(NSString *event, NSString *msg, NSDictionary *payload) {
    if (!YTMUDebugUploadAllowed(@"info")) {
        sendDebugLog([NSString stringWithFormat:@"%@: %@ %@", event, msg, payload ?: @{}]);
        return;
    }
    NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithDictionary:payload ?: @{}];
    if (g_currentVideoID) dict[@"videoId"] = g_currentVideoID;
    dict[@"playbackTime"] = @(g_currentPlaybackTime);
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"type": @"APP_LOG", @"event": event, @"level": @"info", @"message": msg, @"payload": dict} options:0 error:nil];
    if (json) {
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"%@/log", YTMUApiBase()]]];
        req.HTTPMethod = @"POST";
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = json;
        [[[NSURLSession sharedSession] dataTaskWithRequest:req] resume];
    }
    sendDebugLog([NSString stringWithFormat:@"%@: %@ %@", event, msg, dict]);
}

NSString *YTMULyricsCacheDirectory(void) {
    NSString *cache = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [cache stringByAppendingPathComponent:@"YTMU_LyricsCache"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}
NSString *YTMULyricsCachePathForVideoID(NSString *vid) {
    if (!vid.length) return nil;
    NSString *safe = [vid stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [[YTMULyricsCacheDirectory() stringByAppendingPathComponent:safe] stringByAppendingPathExtension:@"json"];
}
BOOL YTMULyricsCacheEnabled(void) {
    NSDictionary *s = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    if (!s[@"lyricsCacheEnabled"]) return YES;
    return [s[@"lyricsCacheEnabled"] boolValue];
}
NSInteger YTMULyricsCacheMaxCount(void) {
    NSDictionary *s = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    NSInteger v = [s[@"lyricsCacheMaxCount"] integerValue];
    return v > 0 ? v : 200;
}
NSInteger YTMULyricsCacheMaxSizeMB(void) {
    NSDictionary *s = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    NSInteger v = [s[@"lyricsCacheMaxSizeMB"] integerValue];
    return v > 0 ? v : 50;
}
NSInteger YTMULyricsCacheFormatVersion(void) {
    // Bump when the lyrics array shape changes in a way that makes old cached
    // data invalid (real per-word durations / last-word timing). Sent to the
    // server as `cv` on /api/lyrics/check; older values make the server answer
    // upgrade=1 so the client refetches and self-heals.
    //
    // THIS MUST EQUAL server/cache.py _CACHE_FORMAT_VERSION. It sat at 2 while
    // the server was on 3, which made /api/lyrics/check permanently report
    // format_stale for every song (routes_lyrics.py: `client_ver <
    // _CACHE_FORMAT_VERSION`), so the device refetched lyrics it already had,
    // once per song, forever. The server stamps `cv` into every payload it
    // sends (routes_lyrics `_prepare_entry_for_download`); the client ignored
    // that and stamped this constant instead, so it could never converge.
    return 4;
}
NSInteger YTMULyricsCacheParserEpoch(void) {
    // The TEXT epoch, and it must EQUAL server/cache.py `_PARSER_EPOCH`.
    //
    // `cv` above is the wrong gate for a parser fix on purpose: a parser change
    // keeps the payload's SHAPE and changes what the words are, so every device
    // entry written before the fix stays perfectly loadable and the phone keeps
    // drawing the old text -- from its own file, not from the server, so the
    // server's epoch sweep cannot reach it either. That is how a line kept
    // printing a reading the parser had already learned to strip: the file said
    // `ぎゅって抱いた空（ぎゅたて抱いた空）` and no request was ever going to
    // change that.
    //
    // Bumping this drops every cached entry, which is the point: the next play
    // refetches and the phone shows what the current parser produces. Keep it in
    // step with cache.py or the device silently diverges from the server.
    // It was left at 4 while server/cache.py moved 5 -> 6 for the three-state
    // `space` fix (background-vocal gaps), so those entries kept passing the
    // pe gate forever with the OLD text: a parser bump that never reached the
    // phone. 6 makes the one-time drop happen.
    return 6;
}
NSInteger YTMULyricsCacheVersionForVideoID(NSString *videoID) {
    if (!videoID.length) return 0;
    NSString *path = YTMULyricsCachePathForVideoID(videoID);
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return 0;
    NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![dict isKindOfClass:[NSDictionary class]]) return 0;
    return [dict[@"cv"] integerValue];
}
BOOL YTMULyricsIsUsable(NSArray *lyrics, NSDictionary *dict) {
    // Mirrors the server's is_not_found_result: empty, flagged, error-source,
    // or single "No lyrics found" line. Guards both disk and memory caches.
    if (![lyrics isKindOfClass:[NSArray class]] || lyrics.count == 0) return NO;
    if ([dict[@"not_found"] boolValue]) return NO;
    id src = dict[@"source"];
    if ([src isKindOfClass:[NSString class]] &&
        ([src isEqualToString:@"none"] || [src isEqualToString:@"error"])) return NO;
    if (lyrics.count == 1 && [lyrics[0] isKindOfClass:[NSDictionary class]]) {
        id t = lyrics[0][@"text"];
        if ([t isKindOfClass:[NSString class]] && [t containsString:@"No lyrics found"]) return NO;
    }
    return YES;
}
void YTMULyricsCacheSave(NSString *videoID, NSArray *lyrics) {
    if (!YTMULyricsCacheEnabled() || !videoID.length) return;
    NSString *path = YTMULyricsCachePathForVideoID(videoID);
    if (!path) return;
    // An entry written by an older format is worse than no entry: get_cached
    // on the server and YTMULyricsCacheLoad here both happily read a file
    // whose shape no longer matches what the renderer expects. Drop it on save
    // so the next fetch refills it.
    NSInteger existingCV = YTMULyricsCacheVersionForVideoID(videoID);
    if (existingCV > 0 && existingCV != YTMULyricsCacheFormatVersion()) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
    // Never persist not-found/empty results: drop any stale file instead so
    // a later fetch retries instead of serving a cached miss forever.
    if (![lyrics isKindOfClass:[NSArray class]] || lyrics.count == 0) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        return;
    }
    NSDictionary *dict = @{@"lyrics": lyrics, @"ts": @([[NSDate date] timeIntervalSince1970]), @"videoID": videoID, @"cv": @(YTMULyricsCacheFormatVersion()), @"pe": @(YTMULyricsCacheParserEpoch()), @"lang": YTMUTargetLang()};
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (data) [data writeToFile:path atomically:YES];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        NSString *dir = YTMULyricsCacheDirectory();
        NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
        if (!files) return;
        NSInteger maxCount = YTMULyricsCacheMaxCount();
        if ((NSInteger)files.count > maxCount) {
            NSMutableArray *infos = [NSMutableArray array];
            for (NSString *f in files) {
                NSString *fp = [dir stringByAppendingPathComponent:f];
                NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:fp error:nil];
                NSDate *mod = attr[NSFileModificationDate] ?: [NSDate distantPast];
                [infos addObject:@{@"path": fp, @"date": mod}];
            }
            [infos sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b){
                return [a[@"date"] compare:b[@"date"]];
            }];
            NSInteger toRemove = files.count - maxCount;
            for (NSInteger i=0; i<toRemove; i++) {
                [[NSFileManager defaultManager] removeItemAtPath:infos[i][@"path"] error:nil];
            }
        }
        NSInteger maxBytes = YTMULyricsCacheMaxSizeMB() * 1024 * 1024;
        NSArray *allFiles = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
        unsigned long long total = 0;
        NSMutableArray *sized = [NSMutableArray array];
        for (NSString *f in allFiles) {
            NSString *fp = [dir stringByAppendingPathComponent:f];
            NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:fp error:nil];
            unsigned long long sz = [attr fileSize];
            NSDate *mod = attr[NSFileModificationDate] ?: [NSDate distantPast];
            total += sz;
            [sized addObject:@{@"path": fp, @"size": @(sz), @"date": mod}];
        }
        if (total > (unsigned long long)maxBytes) {
            [sized sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b){
                return [a[@"date"] compare:b[@"date"]];
            }];
            for (NSDictionary *info in sized) {
                if (total <= (unsigned long long)maxBytes) break;
                [[NSFileManager defaultManager] removeItemAtPath:info[@"path"] error:nil];
                total -= [info[@"size"] unsignedLongLongValue];
            }
        }
    });
}
NSArray *YTMULyricsCacheLoad(NSString *videoID) {
    if (!YTMULyricsCacheEnabled() || !videoID.length) return nil;
    NSString *path = YTMULyricsCachePathForVideoID(videoID);
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    NSArray *lyrics = dict[@"lyrics"];
    if ([lyrics isKindOfClass:[NSArray class]] && lyrics.count) {
        // A stale format version is dropped here, exactly like an expired TTL:
        // the file is unreadable as current, so serving it would show whatever
        // the old shape rendered. This is the device half of the server's
        // `_CACHE_FORMAT_VERSION` gate.
        NSInteger cv = [dict[@"cv"] integerValue];
        if (cv > 0 && cv != YTMULyricsCacheFormatVersion()) {
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            return nil;
        }
        // Same idea for the TEXT: an entry parsed by an older parser is readable
        // but wrong, and only a refetch fixes it. Missing `pe` counts as stale --
        // every file written before this gate existed is exactly the case.
        // Wrong-language entries (2027-01-03: zh lyrics cached with an
        // English translation because loc= sent the device language)
        // must never serve again. Missing lang = written before this
        // gate = suspect, drop it.
        NSString *cachedLang = dict[@"lang"];
        if (![cachedLang isEqualToString:YTMUTargetLang()]) {
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            return nil;
        }
        NSInteger pe = [dict[@"pe"] integerValue];
        if (pe != YTMULyricsCacheParserEpoch()) {
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            return nil;
        }
        NSTimeInterval ts = [dict[@"ts"] doubleValue];
        if (ts > 0 && [[NSDate date] timeIntervalSince1970] - ts > 7*24*3600) {
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            return nil;
        }
        return lyrics;
    }
    return nil;
}
NSDictionary * __attribute__((unused)) YTMULyricsCacheStats(void) {
    NSString *dir = YTMULyricsCacheDirectory();
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil] ?: @[];
    unsigned long long total = 0;
    for (NSString *f in files) {
        NSString *fp = [dir stringByAppendingPathComponent:f];
        NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:fp error:nil];
        total += [attr fileSize];
    }
    return @{@"count": @(files.count), @"size": @(total), @"sizeMB": @(total/1024.0/1024.0)};
}
void __attribute__((unused)) YTMULyricsCacheClearAll(void) {
    NSString *dir = YTMULyricsCacheDirectory();
    [[NSFileManager defaultManager] removeItemAtPath:dir error:nil];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    if (g_lyricsCache) [g_lyricsCache removeAllObjects];
}

#pragma mark - Canonical lyrics hashing (matches server lyrics_content_hash)

typedef NSMutableData *MutableDataRef;

static void _append_int32_be(MutableDataRef buf, int32_t v) {
    uint8_t bytes[4] = { (v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF };
    [buf appendBytes:bytes length:4];
}
static void _append_int8(MutableDataRef buf, int8_t v) {
    [buf appendBytes:&v length:1];
}


static NSData *YTMULyricsCanonicalData(NSArray *lyrics) {
    if (!lyrics || lyrics.count == 0) return [NSData data];
    // Sort by startTimeMs
    NSArray *sorted = [lyrics sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        int64_t aStart = [a[@"startTimeMs"] longLongValue] ?: (int64_t)round([a[@"time"] doubleValue] * 1000);
        int64_t bStart = [b[@"startTimeMs"] longLongValue] ?: (int64_t)round([b[@"time"] doubleValue] * 1000);
        return aStart < bStart ? NSOrderedAscending : (aStart > bStart ? NSOrderedDescending : NSOrderedSame);
    }];
    MutableDataRef buf = [NSMutableData data];
    for (NSDictionary *line in sorted) {
        int64_t start = [line[@"startTimeMs"] longLongValue] ?: (int64_t)round([line[@"time"] doubleValue] * 1000);
        int64_t dur = [line[@"durationMs"] longLongValue] ?: (int64_t)round([line[@"duration"] doubleValue] * 1000);
        NSString *text = line[@"text"] ?: @"";
        NSString *trans = line[@"translated"] ?: @"";
        int8_t ws = [line[@"wordSynced"] boolValue] ? 1 : 0;
        NSArray *parts = line[@"parts"] ?: @[];
        NSData *textData = [text dataUsingEncoding:NSUTF8StringEncoding];
        NSData *transData = [trans dataUsingEncoding:NSUTF8StringEncoding];
        _append_int32_be(buf, (int32_t)start);
        _append_int32_be(buf, (int32_t)dur);
        _append_int32_be(buf, (int32_t)textData.length);
        [buf appendData:textData];
        _append_int32_be(buf, (int32_t)transData.length);
        [buf appendData:transData];
        _append_int8(buf, ws);
        _append_int32_be(buf, (int32_t)parts.count);
        for (NSDictionary *p in parts) {
            NSString *words = p[@"words"] ?: @"";
            NSData *wordsData = [words dataUsingEncoding:NSUTF8StringEncoding];
            int64_t pStart = [p[@"startTimeMs"] longLongValue];
            int64_t pDur = [p[@"durationMs"] longLongValue];
            _append_int32_be(buf, (int32_t)wordsData.length);
            [buf appendData:wordsData];
            _append_int32_be(buf, (int32_t)pStart);
            _append_int32_be(buf, (int32_t)pDur);
        }
    }
    return [buf copy];
}

NSString *YTMULyricsContentHash(NSString *videoID) {
    NSArray *lyrics = YTMULyricsCacheLoad(videoID);
    if (!lyrics) return nil;
    NSData *canon = YTMULyricsCanonicalData(lyrics);
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(canon.bytes, (CC_LONG)canon.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

NSArray *YTMULyricsCacheEntries(void) {
    NSMutableArray *entries = [NSMutableArray array];
    NSString *dir = YTMULyricsCacheDirectory();
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil] ?: @[];
    for (NSString *f in files) {
        if (![f hasSuffix:@".json"]) continue;
        NSString *vid = [f stringByDeletingPathExtension];
        NSArray *lyrics = YTMULyricsCacheLoad(vid);
        if (!lyrics) continue;
        NSData *data = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:f]];
        NSInteger cv = 0;
        if (data) {
            NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            cv = [dict[@"cv"] integerValue];
        }
        NSString *hash = YTMULyricsContentHash(vid);
        NSString *tier = YTMULyricsTier(lyrics);
        [entries addObject:@{@"video_id": vid, @"hash": hash ?: @"", @"cv": @(cv), @"tier": tier}];
    }
    return [entries copy];
}

static void ytmu_precachePost(NSArray *validVids, NSString *lang, BOOL full) {
    if (!validVids.count) return;
    NSString *urlStr = [NSString stringWithFormat:@"%@/api/lyrics/precache", YTMUApiBase()];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return;

    NSMutableDictionary *body = [NSMutableDictionary dictionary];
    body[@"video_ids"] = validVids;
    body[@"lang"] = lang ?: YTMUTargetLang();
    if (full) body[@"full"] = @YES;

    NSString *jwt = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"][@"ytmuJwtToken"];
    if (jwt && jwt.length) body[@"jwt"] = jwt;

    NSData *jsonBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    if (!jsonBody) return;

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = jsonBody;
    req.timeoutInterval = 10.0;

    NSString *tag = full ? @"all" : @"fast";
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error) {
            sendDebugLog([NSString stringWithFormat:@"[PRECACHE] Request failed: %@", error.localizedDescription]);
            return;
        }
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
        if (http.statusCode != 200) {
            sendDebugLog([NSString stringWithFormat:@"[PRECACHE] HTTP %ld", (long)http.statusCode]);
            return;
        }
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (!json) return;
        sendDebugLog([NSString stringWithFormat:@"[PRECACHE] Queued %@ videos (%@, job: %@)",
                      @(validVids.count), tag, json[@"job_id"] ?: @"?"]);
    }] resume];
}

void YTMULyricsPrecacheQueue(NSArray *videoIDs, NSString *lang, BOOL useFull) {
    if (!videoIDs || videoIDs.count == 0) return;
    if (!lang.length) lang = YTMUTargetLang();

    NSMutableArray *validVids = [NSMutableArray array];
    for (NSString *vid in videoIDs) {
        if ([vid isKindOfClass:[NSString class]] && vid.length && _safe_cache_component(vid)) {
            [validVids addObject:vid];
            if (validVids.count >= 20) break;
        }
    }
    if (validVids.count == 0) return;

    if (useFull) {
        ytmu_precachePost(validVids, lang, YES);
        return;
    }
    // The track that plays next gets the full pipeline: every provider is
    // raced (so the server holds the whole list in RAM and the switcher is
    // armed the moment it starts) and only the winner is cached. The rest of
    // the queue stays on the cheap fast path.
    ytmu_precachePost(@[validVids.firstObject], lang, YES);
    if (validVids.count > 1) {
        ytmu_precachePost([validVids subarrayWithRange:NSMakeRange(1, validVids.count - 1)], lang, NO);
    }
    YTMUPrefetchProviderLyrics(validVids, lang);
}

// Prefetch every provider's lyrics for the tracks that are about to play, into
// device RAM. The server already raced them (see YTMULyricsPrecacheQueue), so
// this is one small read per track and no provider traffic at all: when the
// next song starts its switcher is already warm. RAM only -- nothing on disk.
void YTMUPrefetchProviderLyrics(NSArray *videoIDs, NSString *lang) {
    if (!videoIDs.count) return;
    NSMutableArray *todo = [NSMutableArray array];
    for (NSString *vid in videoIDs) {
        if (![vid isKindOfClass:[NSString class]] || !vid.length) continue;
        if (!_safe_cache_component(vid)) continue;
        if (YTMUProviderLyricsCount(vid) > 0) continue;  // already warm
        [todo addObject:vid];
        if (todo.count >= 2) break;
    }
    if (todo.count == 0) return;
    NSString *target = lang.length ? lang : YTMUTargetLang();
    // The full precache is still running for the first track, so give it a
    // moment to land the snapshot before asking for it.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        // /api/lyrics/stream?pdata=1 emits ONLY the provider snapshot: no
        // provider traffic, no lyrics, no translation. It has to be this rather
        // than the live stream because the track has not started, so there is no
        // stream open to carry the `pdata` event -- but it is still one endpoint.
        for (NSString *vid in todo) {
            NSString *urlStr = [NSString stringWithFormat:@"%@/api/lyrics/stream?v=%@&lang=%@&pdata=1",
                                YTMUApiBase(), vid, target];
            NSURL *url = [NSURL URLWithString:urlStr];
            if (!url) continue;
            // Raw SSE read, because this runs before any panel exists: there is
            // no YTMULyricsViewController to hand the event to, and this function
            // is a C entry point called from the queue walk. The completion-handler
            // task form accumulates the WHOLE body before calling back, so `data`
            // is the complete stream, not a chunk.
            NSURLSessionDataTask *task = [[NSURLSession sharedSession]
                dataTaskWithURL:url
              completionHandler:^(NSData *data, NSURLResponse *res, NSError *err) {
                if (err || !data.length) return;
                NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                if (!text.length) return;
                // pdata=1 is one shot (pdata then done), so the first frame is
                // the whole answer.
                NSRange want = [text rangeOfString:@"event: pdata"];
                if (want.location == NSNotFound) return;
                NSRange tail = NSMakeRange(want.location + want.length, text.length - (want.location + want.length));
                NSRange dataLine = [text rangeOfString:@"data: "
                                                options:0
                                                  range:tail];
                if (dataLine.location == NSNotFound) return;
                NSUInteger start = dataLine.location + dataLine.length;
                NSUInteger end = start;
                while (end < text.length) {
                    unichar c = [text characterAtIndex:end];
                    if (c == '\n' || c == '\r') break;
                    end++;
                }
                NSString *body = [text substringWithRange:NSMakeRange(start, end - start)];
                NSData *jsonData = [body dataUsingEncoding:NSUTF8StringEncoding];
                if (!jsonData) return;
                NSDictionary *json = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil];
                NSArray *entries = json[@"providers"];
                if (![json[@"found"] boolValue] || ![entries isKindOfClass:[NSArray class]]) return;
                YTMUProviderLyricsStore(vid, entries);
                sendDebugLog([NSString stringWithFormat:@"[MUSIC] prefetch %lu provider(s) into RAM for %@",
                              (unsigned long)YTMUProviderLyricsCount(vid), vid]);
            }];
            [task resume];
        }
    });
}

BOOL _safe_cache_component(NSString *s) {
    if (!s || !s.length) return NO;
    NSCharacterSet *invalid = [NSCharacterSet characterSetWithCharactersInString:@":/\\?%*|\"<>"];
    return [s rangeOfCharacterFromSet:invalid].location == NSNotFound;
}

// Silent background batch sync, in two halves.
//
// 1. Hash reconcile: POST /api/lyrics/sync with the hashes of what we already
//    hold, save back the `need` entries. This is the direction that keeps
//    cached songs FRESH.
// 2. Server -> device pull: GET /api/cache/list, then GET /api/lyrics
//    (force=0) for songs we do NOT have. Half 1 can never do this, because it
//    only ever answers about entries the request listed -- a song the device
//    has never seen is not in the request, so the server never offers it.
//    This is what actually grows the on-device library.
//
// Both are throttled together (6h) and gated on `lyricsAutoSync`.
//
// 9ce4a26 declared YTMUAutoSyncPullIfDue and called it, but never wrote either
// it or the YTMUAutoSyncPullMax it passes. A bare call to a function that is
// declared and never defined is an implicit declaration in C, which is a hard
// error in C99 and later -- it is what killed CI run 36843432282. Both are
// below now.

// How many songs one pull may download. The server's /api/cache/list returns
// them newest-first, so the cap keeps the pull on the recent end of the library
// instead of walking all of it every 6h.
static NSInteger YTMUAutoSyncPullMax(void) {
    return 60;
}

// One server->device pull for a single song. force=0 is the whole point: the
// server already holds this entry, so it serves from disk instead of running the
// provider race. Returns YES when something was saved.
static BOOL YTMUAutoSyncPullOne(NSString *videoID, NSString *lang, BOOL autoZh) {
    if (!videoID.length) return NO;
    NSString *urlStr = [NSString stringWithFormat:@"%@/api/lyrics?v=%@&lang=%@&force=0",
                        YTMUApiBase(), videoID, lang ?: YTMUTargetLang()];
    // The query key is `az`, not `auto_zh`: routes_lyrics.py:151 reads
    // request.args.get('az'). `auto_zh` is the JSON body spelling, used by
    // /api/lyrics/sync, and sending it here would silently drop the setting.
    if (autoZh) urlStr = [urlStr stringByAppendingString:@"&az=1"];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return NO;

    __block BOOL saved = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [[NSURLSession sharedSession]
        dataTaskWithURL:url
      completionHandler:^(NSData *data, NSURLResponse *res, NSError *err) {
        if (err || !data) { dispatch_semaphore_signal(done); return; }
        NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSArray *lyrics = [root isKindOfClass:[NSDictionary class]] ? root[@"lyrics"] : nil;
        if (YTMULyricsIsUsable(lyrics, root)) {
            YTMULyricsCacheSave(videoID, lyrics);
            if (!g_lyricsCache) g_lyricsCache = [[NSMutableDictionary alloc] init];
            g_lyricsCache[videoID] = lyrics;
            saved = YES;
        }
        dispatch_semaphore_signal(done);
    }];
    [task resume];
    // 20s per song, and never longer than the whole budget: this runs on a
    // background queue from YTMUAutoSyncIfDue, and a hung request must not pin
    // it forever.
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC));
    dispatch_semaphore_wait(done, deadline);
    return saved;
}

// The server->device half: ask what the server holds, then download the songs
// this device does NOT have yet. Serial on purpose -- one at a time keeps the
// request rate flat and makes the budget exact. Runs on the utility queue
// YTMUAutoSyncIfDue hops to before reaching this; never the main thread.
static void YTMUAutoSyncPullIfDue(NSString *lang, BOOL autoZh, NSInteger budget) {
    if (budget <= 0) return;
    NSString *listStr = [NSString stringWithFormat:@"%@/api/cache/list?limit=%ld&lang=%@",
                         YTMUApiBase(), (long)(budget * 4), lang ?: YTMUTargetLang()];
    NSURL *listURL = [NSURL URLWithString:listStr];
    if (!listURL) return;

    __block NSArray *items = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [[NSURLSession sharedSession]
        dataTaskWithURL:listURL
      completionHandler:^(NSData *data, NSURLResponse *res, NSError *err) {
        if (!err && data) {
            NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([root isKindOfClass:[NSDictionary class]] &&
                [root[@"items"] isKindOfClass:[NSArray class]]) {
                items = root[@"items"];
            }
        }
        dispatch_semaphore_signal(done);
    }];
    [task resume];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)));
    if (!items.count) return;

    NSInteger downloaded = 0;
    for (id row in items) {
        if (downloaded >= budget) break;
        if (![row isKindOfClass:[NSDictionary class]]) continue;
        NSString *vid = row[@"video_id"];
        NSString *rowLang = row[@"lang"];
        if (![vid isKindOfClass:[NSString class]] || !vid.length) continue;
        // The list endpoint already filters by lang, but a row with no lang of
        // its own would be re-fetched under the wrong key.
        if (![rowLang isKindOfClass:[NSString class]] || ![rowLang isEqualToString:lang]) continue;
        // The only thing worth downloading is something we are missing.
        if (YTMULyricsCacheLoad(vid)) continue;
        if (YTMUAutoSyncPullOne(vid, rowLang, autoZh)) downloaded++;
    }
    if (downloaded > 0) {
        sendDebugLog([NSString stringWithFormat:@"[SYNC] background auto-sync pulled %ld new song(s)",
                      (long)downloaded]);
    }
}

void YTMUAutoSyncIfDue(void) {
    if (!YTMULyricsPreference(@"lyricsAutoSync", YES)) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - [ud doubleForKey:@"YTMUAutoSyncAt"] < 6 * 3600) return;
    [ud setDouble:now forKey:@"YTMUAutoSyncAt"];
    // Everything below blocks on network semaphores -- up to 20s per request
    // and per pulled song. Both call sites are MAIN-thread (launch +2s and the
    // foreground observers), and a slow server pinned the main thread past the
    // scene-create watchdog allowance: iOS killed the app 0x8BADF00D
    // (LiveContainer-2026-10-16 .ips: YTMUAutoSyncIfDue ->
    // _dispatch_semaphore_wait_slow at 19.65s wall clock). The cheap guard
    // above stays on the caller's thread; everything network-shaped waits on
    // a queue that is allowed to.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *lang = YTMUTargetLang();
        BOOL autoZh = YTMULyricsPreference(@"lyricsAutoZhConvert", YES);

        NSArray *cacheEntries = YTMULyricsCacheEntries();
        if (cacheEntries.count) {
        NSMutableArray *entries = [NSMutableArray array];
        for (NSDictionary *e in cacheEntries) {
            NSString *vid = e[@"video_id"];
            NSString *hash = e[@"hash"];
            if (!vid.length || !hash.length) continue;
            [entries addObject:@{@"video_id": vid, @"hash": hash,
                                 @"cv": e[@"cv"] ?: @(YTMULyricsCacheFormatVersion()),
                                 @"tier": e[@"tier"] ?: @""}];
            if (entries.count >= 500) break;
        }
        if (entries.count) {
            NSDictionary *body = @{@"lang": lang,
                                   @"auto_zh": @(autoZh),
                                   @"entries": entries,
                                   @"regenerate": @NO,
                                   @"max_items": @500};
            NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
            if (bodyData) {
                NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/api/lyrics/sync", YTMUApiBase()]];
                if (url) {
                    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
                    req.HTTPMethod = @"POST";
                    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
                    req.HTTPBody = bodyData;
                    req.timeoutInterval = 30.0;
                    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *res, NSError *err) {
                        if (err || !data) return;
                        NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                        if (![root isKindOfClass:[NSDictionary class]]) return;
                        NSInteger saved = 0;
                        for (NSDictionary *entry in root[@"need"]) {
                            if (![entry isKindOfClass:[NSDictionary class]]) continue;
                            NSString *vid = entry[@"videoID"];
                            NSArray *lyrics = entry[@"lyrics"];
                            if (!vid.length || !YTMULyricsIsUsable(lyrics, entry)) continue;
                            YTMULyricsCacheSave(vid, lyrics);
                            if (!g_lyricsCache) g_lyricsCache = [[NSMutableDictionary alloc] init];
                            g_lyricsCache[vid] = lyrics;
                            saved++;
                        }
                        sendDebugLog([NSString stringWithFormat:@"[SYNC] background auto-sync saved %ld", (long)saved]);
                    }] resume];
                }
            }
        }
        }
        YTMUAutoSyncPullIfDue(lang, autoZh, YTMUAutoSyncPullMax());
    });
}

// ============================================================
// Queue precache trigger
//
// This used to hang off `%hook YTMQueueConfigImpl -setQueueModel:`. That class
// is a *config* -- every other hook on it in this tweak is a plain getter
// (autoplayEnabled, isMobileAudioTierScreenedCastEnabled, noVideoModeEnabled*)
// and it has no setQueueModel: setter, so the hook installed a method nobody
// ever called. YTMULyricsPrecacheQueue was dead code and no POST to
// /api/lyrics/precache ever left the phone, which is why the "Precache queue
// (next 5)" switch did nothing.
//
// Two triggers that the app is known to run drive it now:
//   1. YTMUSongDidChange, the notification the whole lyrics system already uses
//      (posted on every track change), so the sweep runs as soon as a song
//      starts -- minutes before those tracks are needed.
//   2. A 20s queue snapshot on the main queue, for when the queue changes while
//      the same track keeps playing.
// The snapshot only POSTs when the up-next id list actually changed, so the
// sweep is idempotent and cannot spam the server.
// ============================================================
static const NSInteger YTMU_PRECACHE_MAX = 5;       // "next 5" from the setting
static const NSTimeInterval YTMU_PRECACHE_MIN_GAP = 15.0;
static NSString *g_ytmuPrecacheSignature = nil;
static NSTimeInterval g_ytmuPrecacheLastPost = 0.0;
static BOOL g_ytmuPrecacheWarnedNoQueue = NO;
static dispatch_source_t g_ytmuPrecacheTimer = nil;

// A hop that answered with something that is not an object (a selector we
// guessed exists but is declared to return a scalar on the real class) must
// never be messaged. Small values are what a scalar return looks like.
static BOOL ytmu_isObj(id o) {
    return o && o != (id)[NSNull null] && ((uintptr_t)o) > 0x1000;
}

static NSString *ytmu_itemVideoID(id item) {
    if (!ytmu_isObj(item)) return nil;
    if ([item isKindOfClass:[NSString class]]) return (NSString *)item;
    if ([item respondsToSelector:@selector(videoId)]) {
        @try { id v = [item videoId]; if ([v isKindOfClass:[NSString class]]) return v; }
        @catch (NSException *e) { /* optional selector */ }
    }
    if ([item respondsToSelector:@selector(contentVideoId)]) {
        @try { id v = [item contentVideoId]; if ([v isKindOfClass:[NSString class]]) return v; }
        @catch (NSException *e) { /* optional selector */ }
    }
    return nil;
}

// Walk up to `depth` hops from `obj` looking for something that answers one of
// the item-list selectors. Probed, never assumed, so a renamed selector costs
// us the list and nothing else.
static NSArray *ytmu_queueItemsWithinDepth(id obj, NSInteger depth) {
    if (!ytmu_isObj(obj)) return nil;
    NSArray *cands = nil;
    if ([obj respondsToSelector:@selector(upNextItems)]) {
        @try { cands = [obj upNextItems]; } @catch (NSException *e) { cands = nil; }
    }
    if (![cands isKindOfClass:[NSArray class]] && [obj respondsToSelector:@selector(queueItems)]) {
        @try { cands = [obj queueItems]; } @catch (NSException *e) { cands = nil; }
    }
    if (![cands isKindOfClass:[NSArray class]] && [obj respondsToSelector:@selector(nextItems)]) {
        @try { cands = [obj nextItems]; } @catch (NSException *e) { cands = nil; }
    }
    // `items` last: on a store it is the whole queue including what is playing,
    // which the caller filters, but on unrelated objects it is something else.
    if (![cands isKindOfClass:[NSArray class]] && [obj respondsToSelector:@selector(items)]) {
        @try { cands = [obj items]; } @catch (NSException *e) { cands = nil; }
    }
    if ([cands isKindOfClass:[NSArray class]] && cands.count >= 2) return cands;
    if (depth <= 1) return nil;

    // Hops, most specific first. ytmu_queueItemsWithinDepth no-ops on a nil or
    // non-object argument, so a miss just falls through to the next one.
    if ([obj respondsToSelector:@selector(queueController)]) {
        id n = nil; @try { n = [obj queueController]; } @catch (NSException *e) { n = nil; }
        NSArray *f = ytmu_queueItemsWithinDepth(n, depth - 1); if (f) return f;
    }
    if ([obj respondsToSelector:@selector(queueStore)]) {
        id n = nil; @try { n = [obj queueStore]; } @catch (NSException *e) { n = nil; }
        NSArray *f = ytmu_queueItemsWithinDepth(n, depth - 1); if (f) return f;
    }
    if ([obj respondsToSelector:@selector(queue)]) {
        id n = nil; @try { n = [obj queue]; } @catch (NSException *e) { n = nil; }
        NSArray *f = ytmu_queueItemsWithinDepth(n, depth - 1); if (f) return f;
    }
    if ([obj respondsToSelector:@selector(watchNextResponse)]) {
        id n = nil; @try { n = [obj watchNextResponse]; } @catch (NSException *e) { n = nil; }
        NSArray *f = ytmu_queueItemsWithinDepth(n, depth - 1); if (f) return f;
    }
    if ([obj respondsToSelector:@selector(upNextResponse)]) {
        id n = nil; @try { n = [obj upNextResponse]; } @catch (NSException *e) { n = nil; }
        NSArray *f = ytmu_queueItemsWithinDepth(n, depth - 1); if (f) return f;
    }
    if ([obj respondsToSelector:@selector(response)]) {
        id n = nil; @try { n = [obj response]; } @catch (NSException *e) { n = nil; }
        NSArray *f = ytmu_queueItemsWithinDepth(n, depth - 1); if (f) return f;
    }
    if ([obj respondsToSelector:@selector(queueModel)]) {
        id n = nil; @try { n = [obj queueModel]; } @catch (NSException *e) { n = nil; }
        NSArray *f = ytmu_queueItemsWithinDepth(n, depth - 1); if (f) return f;
    }
    return nil;
}

// Up-next video ids, current track removed, capped at the setting's count.
static NSArray *ytmu_upNextVideoIDs(void) {
    UIWindow *keyWin = [UIApplication sharedApplication].keyWindow;
    // Read the weak globals into strong locals first: they can be cleared by
    // the time they are used, and a weak read passed straight as an argument
    // is a write-back access the compiler rejects.
    id player = g_activePlayer;
    id nowPlaying = g_activeNowPlayingVC;
    id rootVC = keyWin.rootViewController;
    NSMutableArray *roots = [NSMutableArray array];
    if (ytmu_isObj(player)) [roots addObject:player];
    if (ytmu_isObj(nowPlaying)) [roots addObject:nowPlaying];
    if (ytmu_isObj(keyWin)) [roots addObject:keyWin];
    if (ytmu_isObj(rootVC)) [roots addObject:rootVC];

    NSArray *items = nil;
    for (id root in roots) {
        items = ytmu_queueItemsWithinDepth(root, 3);
        if (items) break;
    }
    if (items.count < 2) return nil;

    NSString *current = YTMUResolveCurrentVideoID();
    NSMutableArray *upNext = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (id item in items) {
        if (upNext.count >= YTMU_PRECACHE_MAX) break;
        NSString *vid = ytmu_itemVideoID(item);
        if (!vid.length || !_safe_cache_component(vid)) continue;
        if (current.length && [vid isEqualToString:current]) continue;
        if ([seen containsObject:vid]) continue;
        [seen addObject:vid];
        [upNext addObject:vid];
    }
    return upNext.count ? upNext : nil;
}

static void ytmu_precacheQueueTick(void) {
    if (!YTMULyricsPreference(@"lyricsPrecacheQueue", YES)) return;

    NSArray *upNext = ytmu_upNextVideoIDs();
    if (upNext.count == 0) {
        // One shot, so a build where the queue walk finds nothing says why
        // instead of looking like a dead switch.
        if (!g_ytmuPrecacheWarnedNoQueue) {
            g_ytmuPrecacheWarnedNoQueue = YES;
            sendDebugLog(@"[PRECACHE] queue walk found no up-next list - nothing to precache");
        }
        return;
    }
    g_ytmuPrecacheWarnedNoQueue = NO;

    NSString *sig = [upNext componentsJoinedByString:@","];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if ([g_ytmuPrecacheSignature isEqualToString:sig]) return;
    if (now - g_ytmuPrecacheLastPost < YTMU_PRECACHE_MIN_GAP) return;
    g_ytmuPrecacheSignature = sig;
    g_ytmuPrecacheLastPost = now;

    sendDebugLog([NSString stringWithFormat:@"[PRECACHE] queue changed, precaching %lu: %@",
                  (unsigned long)upNext.count, sig]);
    // The immediate next track gets the full pipeline, the rest the fast one
    // (see YTMULyricsPrecacheQueue).
    YTMULyricsPrecacheQueue(upNext, YTMUTargetLang(), NO);
}

NSString *YTMUResolveCurrentVideoID(void) {
    if (g_currentVideoID.length) return g_currentVideoID;
    YTPlayerViewController *player = g_activePlayer;
    if (player) {
        NSString *vid = nil;
        if ([player respondsToSelector:@selector(currentVideoID)]) {
            @try { vid = [player currentVideoID]; } @catch (NSException *e) { vid = nil; }
        }
        if (!vid.length && [player respondsToSelector:@selector(contentVideoID)]) {
            @try { vid = [player contentVideoID]; } @catch (NSException *e) { vid = nil; }
        }
        if (vid.length) {
            g_currentVideoID = [vid copy];
            [[NSNotificationCenter defaultCenter] postNotificationName:@"YTMUSongDidChange" object:g_currentVideoID];
            return g_currentVideoID;
        }
    }
    return nil;
}

%hook YTPlayerViewController
- (void)playbackController:(id)arg1 didActivateVideo:(id)arg2 withPlaybackData:(id)arg3 {
    %orig;
    g_activePlayer = self;
    g_currentPlaybackTime = 0.0;
    if (self.currentVideoID) {
        if (![self.currentVideoID isEqualToString:g_currentVideoID]) {
            g_currentVideoID = self.currentVideoID;
            [[NSNotificationCenter defaultCenter] postNotificationName:@"YTMUSongDidChange" object:g_currentVideoID];
        } else {
            [[NSNotificationCenter defaultCenter] postNotificationName:@"YTMUSongDidChange" object:g_currentVideoID];
        }
    } else {
        sendDebugLog(@"[WARN] didActivateVideo fired but currentVideoID is nil");
    }
}

- (void)playbackController:(id)arg1 didReceivePlaybackPositionTime:(double)time {
    %orig;
    // Heard audio trails the decoder by the Sing lead; the clock the
    // lyrics run on gives that lead back (Vitrine's LeadAt).
    g_currentPlaybackTime = MAX(0., time - YTMUSingRenderLeadSeconds());
    if (!g_currentVideoID.length && [self respondsToSelector:@selector(currentVideoID)]) {
        NSString *vid = nil;
        @try { vid = [self currentVideoID]; } @catch (NSException *e) { vid = nil; }
        if (vid.length) {
            g_currentVideoID = [vid copy];
            sendDebugLog([NSString stringWithFormat:@"[MUSIC] Recovered videoID from playback position: %@", vid]);
            [[NSNotificationCenter defaultCenter] postNotificationName:@"YTMUSongDidChange" object:g_currentVideoID];
        }
    }
}
%end

static NSString *dumpViewHierarchy(UIView *view, int indent) {
    if (!view) return @"";
    NSMutableString *str = [NSMutableString string];
    for (int i = 0; i < indent; i++) [str appendString:@"  "];
    [str appendFormat:@"<%@: %p; frame = (%.1f, %.1f; %.1f, %.1f); hidden = %@; alpha = %.2f; userInteraction = %@",
        NSStringFromClass([view class]), view,
        view.frame.origin.x, view.frame.origin.y, view.frame.size.width, view.frame.size.height,
        view.hidden ? @"YES" : @"NO", view.alpha,
        view.userInteractionEnabled ? @"YES" : @"NO"];
    if (view.tag != 0) {
        [str appendFormat:@"; tag = %ld", (long)view.tag];
    }
    if ([view isKindOfClass:[UILabel class]]) {
        [str appendFormat:@"; text = \"%@\"", ((UILabel *)view).text ?: @""];
    } else if ([view isKindOfClass:[UIButton class]]) {
        [str appendFormat:@"; title = \"%@\"", [((UIButton *)view) titleForState:UIControlStateNormal] ?: @""];
    }
    if (view.gestureRecognizers.count > 0) {
        [str appendFormat:@"; gestures = %lu", (unsigned long)view.gestureRecognizers.count];
    }
    [str appendString:@">\n"];
    for (UIView *sub in view.subviews) {
        [str appendString:dumpViewHierarchy(sub, indent + 1)];
    }
    return str;
}

static NSString *dumpVCHierarchy(UIViewController *vc, int indent) {
    if (!vc) return @"";
    NSMutableString *str = [NSMutableString string];
    for (int i = 0; i < indent; i++) [str appendString:@"  "];
    [str appendFormat:@"<%@: %p; title = \"%@\"; view = %p; isViewLoaded = %@>\n",
        NSStringFromClass([vc class]), vc, vc.title ?: @"", vc.isViewLoaded ? vc.view : nil,
        vc.isViewLoaded ? @"YES" : @"NO"];
    for (UIViewController *child in vc.childViewControllers) {
        [str appendString:dumpVCHierarchy(child, indent + 1)];
    }
    if (vc.presentedViewController && vc.presentedViewController != vc) {
        for (int i = 0; i < indent + 1; i++) [str appendString:@"  "];
        [str appendString:@"[Presented] ->\n"];
        [str appendString:dumpVCHierarchy(vc.presentedViewController, indent + 2)];
    }
    return str;
}

// One lyrics cell's geometry, for the "highlight/base glyph offset" report.
// Static analysis found the wipe pair pinned edge-to-edge by constraints and
// every transform reset paired, so the offset needs the DEVICE's numbers:
// per label the font, the untransformed geometry (bounds + center -- frame is
// the transformed bounding box, which is exactly what shows the offset), the
// transform itself, the alignment, and whether the two labels still carry the
// SAME attributed text (the kern-mismatch class of bug shows up here).
static void dumpLyricsCell(NSMutableString *dump, YTMULyricsCell *cell, NSInteger index) {
    if (!cell) return;
    UILabel *base = cell.lyricLabel;
    UILabel *wipe = cell.wipeLabel;
    [dump appendFormat:@"[CELL %ld] frame = (%.2f, %.2f; %.2f, %.2f) alpha = %.2f hidden = %@\n",
        (long)index, cell.frame.origin.x, cell.frame.origin.y,
        cell.frame.size.width, cell.frame.size.height, cell.alpha,
        cell.hidden ? @"YES" : @"NO"];
    [dump appendFormat:@"  distanceAlpha = %.3f\n", cell.distanceAlpha];
    for (NSUInteger k = 0; k < 2; k++) {
        UILabel *l = (k == 0) ? base : wipe;
        if (!l) { [dump appendFormat:@"  %@ = (nil)\n", k == 0 ? @"lyricLabel" : @"wipeLabel"]; continue; }
        CGAffineTransform t = l.transform;
        BOOL identity = CGAffineTransformIsIdentity(t);
        [dump appendFormat:@"  %@: font = %@ %.2f; bounds = (%.2f, %.2f) center = (%.2f, %.2f) frame = (%.2f, %.2f; %.2f, %.2f)\n",
            k == 0 ? @"lyricLabel" : @"wipeLabel",
            l.font.fontName ?: @"(nil)", l.font.pointSize,
            l.bounds.size.width, l.bounds.size.height,
            l.center.x, l.center.y,
            l.frame.origin.x, l.frame.origin.y, l.frame.size.width, l.frame.size.height];
        [dump appendFormat:@"    transform = %@ a=%.4f b=%.4f c=%.4f d=%.4f tx=%.2f ty=%.2f; align = %ld; text = \"%@\"\n",
            identity ? @"identity" : @"YES",
            t.a, t.b, t.c, t.d, t.tx, t.ty,
            (long)l.textAlignment,
            ([l.text length] > 40 ? [l.text substringToIndex:40] : (l.text ?: @""))];
    }
    if (base && wipe) {
        [dump appendFormat:@"  framesEqual = %@ attributedEqual = %@ attributedLengths = base %lu wipe %lu\n",
            CGRectEqualToRect(base.frame, wipe.frame) ? @"YES" : @"NO",
            [base.attributedText isEqual:wipe.attributedText] ? @"YES" : @"NO",
            (unsigned long)base.attributedText.length,
            (unsigned long)wipe.attributedText.length];
    }
}

// Cells never nest, so a hit ends the subtree walk.
static void walkLyricsCells(NSMutableString *dump, UIView *view, NSInteger *index) {
    if (!view) return;
    if ([view isKindOfClass:[YTMULyricsCell class]]) {
        dumpLyricsCell(dump, (YTMULyricsCell *)view, (*index)++);
        return;
    }
    for (UIView *sub in view.subviews) walkLyricsCells(dump, sub, index);
}

static void sendUIDump(void) {
    if (!YTMUDebugUploadAllowed(@"info")) return;
    NSMutableString *dump = [NSMutableString string];
    [dump appendFormat:@"=== SCREENSHOT UI DUMP at %@ ===\n", [NSDate date]];
    [dump appendFormat:@"Tweak Build: %@.%@ (%@)\n", @OS_STRINGIFY(TWEAK_VERSION), @OS_STRINGIFY(TWEAK_BUILD), @TWEAK_GIT_COMMIT];
    [dump appendFormat:@"Current VideoID: %@\n", g_currentVideoID ?: @"(none)"];
    [dump appendFormat:@"Playback Time: %f\n", g_currentPlaybackTime];
    YTPlayerViewController *dbgPlayer = g_activePlayer;
    if (dbgPlayer) {
        NSString *dbgCurrent = nil, *dbgContent = nil;
        if ([dbgPlayer respondsToSelector:@selector(currentVideoID)]) {
            @try { dbgCurrent = [dbgPlayer currentVideoID]; } @catch (NSException *e) { dbgCurrent = nil; }
        }
        if ([dbgPlayer respondsToSelector:@selector(contentVideoID)]) {
            @try { dbgContent = [dbgPlayer contentVideoID]; } @catch (NSException *e) { dbgContent = nil; }
        }
        [dump appendFormat:@"ActivePlayer: %@ currentVideoID=%@ contentVideoID=%@\n\n",
            NSStringFromClass([dbgPlayer class]), dbgCurrent ?: @"(nil)", dbgContent ?: @"(nil)"];
    } else {
        [dump appendString:@"ActivePlayer: (nil)\n\n"];
    }

    UIWindow *keyWin = [UIApplication sharedApplication].keyWindow;
    if (!keyWin) {
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if (w.isKeyWindow || w.rootViewController) { keyWin = w; break; }
        }
    }

    [dump appendString:@"--- VIEW CONTROLLER HIERARCHY ---\n"];
    if (keyWin && keyWin.rootViewController) {
        [dump appendString:dumpVCHierarchy(keyWin.rootViewController, 0)];
    }

    [dump appendString:@"\n--- WINDOWS & VIEW HIERARCHY ---\n"];
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        [dump appendFormat:@"[WINDOW: %@; frame = (%.1f, %.1f; %.1f, %.1f)]\n",
            NSStringFromClass([w class]), w.frame.origin.x, w.frame.origin.y, w.frame.size.width, w.frame.size.height];
        [dump appendString:dumpViewHierarchy(w, 1)];
    }

    [dump appendString:@"\n--- LYRICS ACTIVE CELLS ---\n"];
    NSInteger cellCount = 0;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        walkLyricsCells(dump, w, &cellCount);
    }
    if (cellCount == 0) [dump appendString:@"(no YTMULyricsCell in any window)\n"];

    NSDictionary *payload = @{
        @"type": @"UI_DUMP",
        @"request_body": dump
    };
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (jsonData) {
        sendDebugLog(@" Screenshot detected, uploading UI dump...");
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"%@/log", YTMUApiBase()]]];
        req.HTTPMethod = @"POST";
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = jsonData;
        [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *res, NSError *err) {
            if (err) {
                sendDebugLog([NSString stringWithFormat:@"[FAIL] UI Dump upload failed: %@", err.localizedDescription]);
            } else {
                sendDebugLog(@"[OK] UI Dump uploaded successfully!");
            }
        }] resume];
    }
}

// Dashboard-requested dump (Debug device command poll): same capture
// and upload path as the screenshot trigger, on the main queue because
// the walk touches live views.
void YTMUDebugRequestUIDump(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        sendUIDump();
    });
}

UIViewController *topMostViewController(void) {
    UIWindow *keyWin = [UIApplication sharedApplication].keyWindow;
    if (!keyWin) {
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if (w.isKeyWindow || w.rootViewController) { keyWin = w; break; }
        }
    }
    UIViewController *top = keyWin.rootViewController;
    while (top.presentedViewController) {
        top = top.presentedViewController;
    }
    return top;
}

BOOL isLyricsEngagementPanel(UIViewController *vc) {
    if (!vc) return NO;
    id obj = (id)vc;

    if ([obj respondsToSelector:@selector(panelIdentifier)]) {
    id pidObj = [obj performSelector:@selector(panelIdentifier)];
    NSString *pid = nil;
    if ([pidObj isKindOfClass:[NSString class]]) {
        pid = pidObj;
    } else if (pidObj) {
        pid = [pidObj description];
    }
    if ([pid.lowercaseString containsString:@"lyric"]) return YES;
}

    if ([obj respondsToSelector:@selector(model)]) {
        id model = [obj performSelector:@selector(model)];
        if (model) {
            NSString *desc = [model description].lowercaseString;
            if ([desc containsString:@"lyric"]) return YES;
        }
    }

    if (vc.title && (
        [vc.title containsString:@"歌詞"] ||
        [vc.title containsString:@"歌词"] ||
        [vc.title.lowercaseString containsString:@"lyric"])) {
        return YES;
    }

    for (UIView *sub in vc.view.subviews) {
        if ([NSStringFromClass([sub class]) containsString:@"EngagementPanelHeader"]) {
            for (UIView *hSub in sub.subviews) {
                if ([hSub isKindOfClass:[UILabel class]]) {
                    NSString *htxt = [(UILabel *)hSub text];
                    if (htxt && (
                        [htxt containsString:@"歌詞"] ||
                        [htxt containsString:@"歌词"] ||
                        [htxt.lowercaseString containsString:@"lyric"])) {
                        return YES;
                    }
                }
            }
        }
    }

    return NO;
}

BOOL isLyricsViewVisibleOnScreen(void) {
    UIWindow *win = [UIApplication sharedApplication].keyWindow;
    if (!win) {
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if (w.isKeyWindow || w.rootViewController) { win = w; break; }
        }
    }
    if (!win) return NO;
    // 9999 = embedded panel lyrics, 9998 = merged portrait lyrics view
    // (a UIView in the player surface, no controller). Either one on
    // screen means lyrics are up.
    UIView *existing = [win viewWithTag:9999];
    if (!existing || existing.hidden || existing.alpha < 0.05 || !existing.window)
        existing = [win viewWithTag:9998];
    if (!existing || existing.hidden || existing.alpha < 0.05 || !existing.window) return NO;
    CGRect screenBounds = [UIScreen mainScreen].bounds;
    CGRect r = [existing convertRect:existing.bounds toView:nil];
    CGRect isect = CGRectIntersection(screenBounds, r);
    return (isect.size.width > 50 && isect.size.height > 100);
}

// The device-count ping (docs/ownership-and-debug.md). ONE random UUID the
// device generated, sent ONLY to /api/app/ping -- the server keeps a salted
// hash + lastSeen + channel and nothing else. Fire-and-forget, once per
// launch, 2s after didFinishLaunching so it never delays startup.
static void YTMUSendCountPing(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *uidKey = @"YTMUCountPingUID";
        NSString *uid = [[NSUserDefaults standardUserDefaults] stringForKey:uidKey];
        if (!uid.length) {
            uid = [[NSUUID UUID] UUIDString];
            [[NSUserDefaults standardUserDefaults] setObject:uid forKey:uidKey];
        }
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@/api/app/ping", YTMUApiBase()]];
        if (!url) return;
        NSDictionary *body = @{@"uid": uid,
                               @"channel": YTMUDebugDeviceEnabled() ? @"debug" : @"stable"};
        NSData *json = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        if (!json) return;
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
        req.HTTPMethod = @"POST";
        req.timeoutInterval = 15;
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = json;
        // The SDK annotates completionHandler nonnull, so nil needs an
        // explicit cast (-Wnonnull is an error under -Werror; the synall
        // stubs carry no nullability, so only CI sees this class).
        SEL taskSel = @selector(dataTaskWithRequest:completionHandler:);
        id task = ((id (*)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *)))objc_msgSend)(
            NSURLSession.sharedSession, taskSel, req, (void (^)(NSData *, NSURLResponse *, NSError *))nil);
        ((void (*)(id, SEL))objc_msgSend)(task, @selector(resume));
    });
}

%hook YTMAppDelegate
- (BOOL)application:(id)app didFinishLaunchingWithOptions:(id)options {
    BOOL result = %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [[YTMUTurnstileManager sharedManager] getJWTTokenWithCompletion:nil];
        YTMUAutoSyncIfDue();
        YTMUSendCountPing();
    });
    return result;
}
%end

%ctor {
    %init;
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationUserDidTakeScreenshotNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        if (YTMULyricsPreference(@"sendLyricsScreenshotDebug", NO) && YTMUDebugUploadAllowed(@"info")) {
            sendUIDump();
        }
    }];
    [[NSNotificationCenter defaultCenter] addObserverForName:@"YTMUClearMemoryCache" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        if (g_lyricsCache) [g_lyricsCache removeAllObjects];
    }];
    void (^prewarmJWT)(NSNotification *) = ^(NSNotification *note) {
        [[YTMUTurnstileManager sharedManager] getJWTTokenWithCompletion:nil];
        YTMUFetchAppSettings();
        YTMUAutoSyncIfDue();
    };
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:prewarmJWT];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:prewarmJWT];
    // Queue precache triggers: the song-change notification (fires for every
    // track, so the up-next tracks are covered minutes before they play) plus a
    // slow snapshot for a queue that is edited mid-track. Both land on the main
    // queue because the walk touches view controllers.
    [[NSNotificationCenter defaultCenter] addObserverForName:@"YTMUSongDidChange" object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        ytmu_precacheQueueTick();
    }];
    // The timer source has to outlive this scope: under ARC a local
    // dispatch_source_t is released on return, and releasing a resumed source
    // cancels it, so it is parked in a file-scope static.
    g_ytmuPrecacheTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (g_ytmuPrecacheTimer) {
        // 20s only bounds how stale the up-next list can get; the tick itself
        // no-ops unless the list actually changed.
        dispatch_source_set_timer(g_ytmuPrecacheTimer, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), 20 * NSEC_PER_SEC, 5 * NSEC_PER_SEC);
        dispatch_source_set_event_handler(g_ytmuPrecacheTimer, ^{ ytmu_precacheQueueTick(); });
        dispatch_resume(g_ytmuPrecacheTimer);
    }
    YTMURegisterLandscapeAutoOpen();
}
