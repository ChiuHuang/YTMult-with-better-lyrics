#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "FFMpegDownloader.h"
#import "Headers/YTUIResources.h"
#import "Headers/YTMActionSheetController.h"
#import "Headers/YTMActionRowView.h"
#import "Headers/YTIPlayerOverlayRenderer.h"
#import "Headers/YTIPlayerOverlayActionSupportedRenderers.h"
#import "Headers/YTMNowPlayingViewController.h"
#import "Headers/YTPlayerView.h"
#import "Headers/YTIThumbnailDetails_Thumbnail.h"
#import "Headers/YTIFormatStream.h"
#import "Headers/YTAlertView.h"
#import "Headers/ELMNodeController.h"
#import "Headers/YTMUBulkHook.h"
#import "LyricsShared.h"

static BOOL YTMU(NSString *key) {
    NSDictionary *YTMUltimateDict = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
    return [YTMUltimateDict[key] boolValue];
}

// THE DOWNLOAD-BADGE CRASH: -[YTPlayerViewController playerResponse]
// unrecognized selector. The header declares the property, but the runtime
// class has to actually implement it -- a YT build where the ivar/property
// was renamed or moved makes the plain `playerVC.playerResponse` read a
// guaranteed crash, on the badge tap path the user most often reaches.
// readOnly: ask the runtime first, catch whatever survives that.
static YTPlayerResponse *YTMUPlayerResponseSafe(YTPlayerViewController *vc) {
    if (!vc || ![vc respondsToSelector:@selector(playerResponse)]) return nil;
    @try {
        return vc.playerResponse;
    } @catch (NSException *e) {
        return nil;
    }
}

// Same reasoning for the two plain reads the old code did unguarded.
static NSString *YTMUPlayerVideoIDSafe(YTPlayerViewController *vc) {
    if (!vc) return nil;
    @try {
        if ([vc respondsToSelector:@selector(contentVideoID)]) return [vc contentVideoID];
        if ([vc respondsToSelector:@selector(currentVideoID)]) return [vc currentVideoID];
    } @catch (NSException *e) {
    }
    return nil;
}

static NSInteger YTMUPlayerDurationSafe(YTPlayerViewController *vc) {
    if (!vc || ![vc respondsToSelector:@selector(currentVideoTotalMediaTime)]) return 0;
    @try {
        return (NSInteger)lround([vc currentVideoTotalMediaTime]);
    } @catch (NSException *e) {
        return 0;
    }
}

// ---------------------------------------------------------------------------
// CAPTURED PLAYBACK STREAMS -- there is no yt-dlp here on purpose.
//
// yt-dlp cannot run in this process (iOS forbids fork/exec, and there is no
// CPython to embed), and the server-side alternative would need the user's
// cookies. It is also unnecessary: the app has ALREADY resolved the audio
// stream for the song it is playing -- that is where the sound comes from --
// so the only thing missing was a look at it. Two layers deliver that look:
// the transport hooks below (NSURLSession / AVURLAsset) for what little still
// crosses them, and the response hooks further down this file, which read the
// URL out of the YTPlayerResponse the watch VC holds while a song plays. Every
// googlevideo audio URL is kept here, keyed by video id, and ffmpeg copies it.
//
// The URL as the app sends it addresses ONE DASH chunk (rn=/sq=/range=).
// Dropping those three params makes the same URL serve the whole track, which
// is exactly what "-i <url> -c copy track.m4a" needs.
// ---------------------------------------------------------------------------

static NSMutableDictionary *YTMUStreamStore(void) {
    static NSMutableDictionary *store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ store = [NSMutableDictionary dictionary]; });
    return store;
}

static NSString *YTMUQueryParam(NSString *query, NSString *key) {
    if (!query.length || !key.length) return nil;
    for (NSString *pair in [query componentsSeparatedByString:@"&"]) {
        NSRange eq = [pair rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        if ([[pair substringToIndex:eq.location] isEqualToString:key]) {
            return [pair substringFromIndex:eq.location + 1];
        }
    }
    return nil;
}

static NSString *YTMUCleanStreamURL(NSString *raw) {
    if (!raw.length) return nil;
    NSMutableArray *keep = [NSMutableArray array];
    for (NSString *pair in [raw componentsSeparatedByString:@"&"]) {
        if (!pair.length) continue;
        NSRange eq = [pair rangeOfString:@"="];
        NSString *key = (eq.location == NSNotFound) ? pair : [pair substringToIndex:eq.location];
        if ([key isEqualToString:@"rn"] || [key isEqualToString:@"sq"] || [key isEqualToString:@"range"]) continue;
        [keep addObject:pair];
    }
    return [keep componentsJoinedByString:@"&"];
}

void YTMUDownloadCaptureStreamURL(NSURL *url) {
    if (!url) return;
    NSString *full = url.absoluteString;
    if (!full.length) return;
    NSString *host = url.host;
    if (![host containsString:@"googlevideo.com"]) return;
    // Audio only. A video URL here would copy a video track into an .m4a, and
    // YT Music does fetch video mime types for the cover art / mini player.
    if (![full containsString:@"mime=audio"]) return;
    NSString *videoID = YTMUQueryParam(full, @"id") ?: YTMUQueryParam(full, @"v");
    NSMutableDictionary *store = YTMUStreamStore();
    @synchronized(store) {
        if (videoID.length) store[videoID] = full;
        store[@"*"] = full;   // newest audio URL seen, whatever song it was
    }
    NSLog(@"[YTMU-DL] captured audio stream vid=%@ host=%@", videoID.length ? videoID : @"?", host);
}

// The song's own URL, else the last one seen: a queue that has already
// preloaded the next track resolves it before the badge is ever tapped.
static NSString *YTMUCapturedStreamURL(NSString *videoID) {
    NSMutableDictionary *store = YTMUStreamStore();
    @synchronized(store) {
        NSString *url = videoID.length ? store[videoID] : nil;
        return url.length ? url : store[@"*"];
    }
}

// Exported read for the Taptic Speaker's live mode (Source/MusicHaptics.x):
// it streams the SAME audio URL the download path uses, in 10 s chunks.
// The captured URL can carry a stale range/rn/sq parameter from the request
// that produced it -- ffmpeg must open the file from its start, so strip
// them exactly the way the download path does.
NSString *YTMUCapturedAudioStreamURL(NSString *videoID) {
    NSString *raw = YTMUCapturedStreamURL(videoID);
    return raw.length ? YTMUCleanStreamURL(raw) : nil;
}

NSString *YTMUSongAudioURL(NSString *videoID) {
    NSMutableDictionary *store = YTMUStreamStore();
    @synchronized(store) { return videoID.length ? YTMUCleanStreamURL(store[videoID]) : nil; }
}

// ---------------------------------------------------------------------------
// RUNTIME PROBE. The capture file (devfecab41d, 300 records over two days)
// settled the assumption this capture was built on: youtubei API calls,
// thumbnails and watchtime stats all cross NSURLSession, but a googlevideo
// media URL NEVER does -- the app's media stack speaks through its own
// transport, invisible to the hooks above. The next hook target is therefore
// whatever private session the player really uses, and the runtime is the one
// that knows its name. One probe per badge tap when the capture came up
// empty: the member names of the player/watch/now-playing classes (keyword
// filtered) plus which ivars are populated with which class. Uploaded through
// the paired debug channel (YTMUDebugDeviceNoteProbe), so only an enrolled
// device can ask for -- or receive -- this.
// ---------------------------------------------------------------------------

static BOOL YTMUProbeKeyword(NSString *name) {
    if (!name.length) return NO;
    static NSArray *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[@"respon", @"stream", @"format", @"media", @"manifest",
                 @"url", @"URL", @"egment", @"layback", @"ata"];
    });
    for (NSString *key in keys) {
        if ([name containsString:key]) return YES;
    }
    return NO;
}

static void YTMUDebugProbeAddClass(NSMutableDictionary *payload, Class startCls,
                                   id instance, NSString *label, NSMutableSet *seen) {
    for (Class cls = startCls; cls; cls = class_getSuperclass(cls)) {
        if (cls == [NSObject class]) break;
        NSString *clsName = NSStringFromClass(cls);
        if (!clsName.length || [seen containsObject:clsName]) return;
        [seen addObject:clsName];

        NSMutableArray *lines = [NSMutableArray array];
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            NSString *sel = NSStringFromSelector(method_getName(methods[i]));
            if (YTMUProbeKeyword(sel)) [lines addObject:[@"m: " stringByAppendingString:sel]];
        }
        free(methods);
        Ivar *ivars = class_copyIvarList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *cname = ivar_getName(ivars[i]);
            NSString *name = cname ? [NSString stringWithUTF8String:cname] : nil;
            if (!name.length) continue;
            const char *tenc = ivar_getTypeEncoding(ivars[i]);
            NSString *type = (tenc && tenc[0]) ? [NSString stringWithUTF8String:tenc] : @"?";
            NSString *line = [NSString stringWithFormat:@"i: %@ (%@)", name, type];
            // Object-typed ivars are safe to READ on a live instance (gated on
            // the encoding's leading '@'), and the class of the value is the
            // one bit we actually need: is there a response object at all, and
            // under which name its records live in THIS build.
            if (instance && [type hasPrefix:@"@"]) {
                @try {
                    id value = object_getIvar(instance, ivars[i]);
                    line = [line stringByAppendingFormat:@" = %@",
                            value ? NSStringFromClass([value class]) : @"nil"];
                } @catch (NSException *e) {
                    line = [line stringByAppendingString:@" = <refused>"];
                }
            }
            [lines addObject:line];
        }
        free(ivars);
        payload[label] = @{@"cls": clsName, @"items": [lines copy]};
        label = [label stringByAppendingString:@"^"];
    }
}


// ---------------------------------------------------------------------------
// SECOND CAPTURE LAYER -- the runtime object, not the transport.
//
// The runtime probe settled where the app actually keeps the resolved stream:
// YTMWatchViewController._currentPlayerResponse is a live YTPlayerResponse
// while a song plays, the delegate callbacks
// -playbackControllerDidActivateVideo:withPlayerResponse: and
// -playbackControllerDidLoadPlayerWithPlaybackData: hand that response over
// once per song load, and the RESPONSE carries the media URLs the transport
// never speaks: playerData.streamingData.adaptiveFormatsArray is one
// YTIFormatStream (URL:) per itag, and hlsManifestURL the legacy HLS playlist
// the sheet code already knew how to parse.
//
// YTMUPlayerResponseSafe exists because a property can vanish between builds,
// and the probe dump had also proven THIS build's player VC answers a
// playerResponse read with an unrecognized-selector crash. Every step here
// teaches the same lesson twice: respondsToSelector first, ivar scan second,
// matching by the CLASS of the value so a renamed property still finds its
// object.
// ---------------------------------------------------------------------------

typedef BOOL (^YTMUIvarPredicate)(id value);

// The first object-typed ivar found on the instance (walking up the hierarchy)
// whose value passes the predicate. Reading a live object's object ivars is
// safe; the @catch is only there for a wild ivar the encoding got wrong.
static id YTMUFirstIvarValue(id obj, YTMUIvarPredicate match) {
    if (!obj) return nil;
    for (Class cls = object_getClass(obj); cls; cls = class_getSuperclass(cls)) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *tenc = ivar_getTypeEncoding(ivars[i]);
            if (!tenc || tenc[0] != '@') continue;
            @try {
                id value = object_getIvar(obj, ivars[i]);
                if (value && match(value)) return value;
            } @catch (NSException *e) {
            }
        }
        free(ivars);
    }
    return nil;
}

// The property if it answers, else what the ivar scan finds. The getter path
// goes through objc_msgSend directly: performSelector with a runtime-chosen
// selector trips the ARC leak warning, and -Werror is on.
static id YTMUGetterOrValue(id obj, SEL getter, YTMUIvarPredicate match) {
    if (!obj) return nil;
    if (getter && [obj respondsToSelector:getter]) {
        @try {
            id value = ((id (*)(id, SEL))objc_msgSend)(obj, getter);
            if (value) return value;
        } @catch (NSException *e) {
        }
    }
    return YTMUFirstIvarValue(obj, match);
}

// The "playerData" level: YTIPlayerResponse directly, OR one YTPlayerResponse
// wrapper below it. The drill proved -playbackControllerDidLoadPlayerWith-
// PlaybackData: hands over a YTPlaybackData wrapper whose inner response the
// original class-match never saw -- the runtime class chain is
// YTPlaybackData -> (YTPlayerResponse) -> YTIPlayerResponse.
static id YTMUResponseData(id response) {
    if (!response) return nil;
    if ([response isKindOfClass:%c(YTIPlayerResponse)]) return response;
    @try {
        if ([response respondsToSelector:@selector(playerData)]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(response, @selector(playerData));
            if ([value isKindOfClass:%c(YTIPlayerResponse)]) return value;
        }
    } @catch (NSException *e) {
    }
    id wrapped = YTMUFirstIvarValue(response, ^BOOL (id v) {
        return [v isKindOfClass:%c(YTPlayerResponse)] || [v isKindOfClass:%c(YTIPlayerResponse)];
    });
    if ([wrapped isKindOfClass:%c(YTPlayerResponse)]) return YTMUResponseData(wrapped);
    return wrapped;
}

static id YTMUStreamingDataFrom(id data) {
    return YTMUGetterOrValue(data, @selector(streamingData),
        ^BOOL (id v) { return [v isKindOfClass:%c(YTIStreamingData)]; });
}

static NSArray *YTMUAdaptiveFormatsFrom(id streaming) {
    if (!streaming) return nil;
    if ([streaming respondsToSelector:@selector(adaptiveFormatsArray)]) {
        @try {
            id arr = ((id (*)(id, SEL))objc_msgSend)(streaming, @selector(adaptiveFormatsArray));
            if ([arr isKindOfClass:[NSArray class]]) return arr;
        } @catch (NSException *e) {
        }
    }
    return YTMUFirstIvarValue(streaming, ^BOOL (id v) { return [v isKindOfClass:[NSArray class]]; });
}

static NSString *YTMUAudioURLFromManifest(NSURL *manifest) {
    if (!manifest) return nil;  // dataWithContentsOfURL: is nonnull-annotated; a nil manifest must not reach it
    NSData *manifestData = [NSData dataWithContentsOfURL:manifest];
    NSString *manifestString = [[NSString alloc] initWithData:manifestData encoding:NSUTF8StringEncoding];
    NSArray *manifestLines = [manifestString componentsSeparatedByString:@"\n"];

    NSArray *groupIDS = @[@"234", @"233"]; // Our priority to find group id 234
    for (NSString *groupID in groupIDS) {
        for (NSString *line in manifestLines) {
            NSString *searchString = [NSString stringWithFormat:@"TYPE=AUDIO,GROUP-ID=\"%@\"", groupID];
            if ([line containsString:searchString]) {
                NSRange startRange = [line rangeOfString:@"https://"];
                NSRange endRange = [line rangeOfString:@"index.m3u8"];

                if (startRange.location != NSNotFound && endRange.location != NSNotFound) {
                    NSRange targetRange = NSMakeRange(startRange.location, NSMaxRange(endRange) - startRange.location);
                    return [line substringWithRange:targetRange];
                }
            }
        }
    }

    return nil;
}

// The best audio URL out of a streamingData object: itag 140 (m4a 128k) when
// the format list carries it, else the first mime=audio entry, else the HLS
// playlist parsed the legacy way. Same host filter as the transport capture --
// a response-holding object may carry URLs other than googlevideo.
static NSString *YTMUAudioURLFromStreaming(id streaming) {
    if (!streaming) return nil;
    NSString *best = nil, *any = nil;
    for (id fmt in YTMUAdaptiveFormatsFrom(streaming)) {
        if (![fmt respondsToSelector:@selector(URL)]) continue;
        NSString *uStr = ((NSString *(*)(id, SEL))objc_msgSend)(fmt, @selector(URL));
        if (![uStr isKindOfClass:[NSString class]]) continue;
        NSURL *u = [NSURL URLWithString:uStr];
        if (!u || ![u.host containsString:@"googlevideo.com"]) continue;
        if (![uStr containsString:@"mime=audio"]) continue;
        if (!any) any = uStr;
        if (!best && [uStr containsString:@"itag=140"]) best = uStr;
        if (best) break;
    }
    if (best) return best;
    if (any) return any;

    NSString *manifest = nil;
    if ([streaming respondsToSelector:@selector(hlsManifestURL)]) {
        @try {
            manifest = ((NSString *(*)(id, SEL))objc_msgSend)(streaming, @selector(hlsManifestURL));
        } @catch (NSException *e) {
        }
    }
    if (manifest.length) {
        NSString *parsed = YTMUAudioURLFromManifest([NSURL URLWithString:manifest]);
        if (parsed.length) return parsed;
    }
    return nil;
}

// When a response arrives and yields no audio URL, that miss is the
// information: one drill-down probe per video+class (never a stream) records
// what each level actually looks like in THIS build, so the next extraction
// change is decided on data, not hope.
static void YTMUDebugNoteResponseProbe(id response, NSString *vid) {
    if (!YTMUDebugDeviceEnabled() || !response) return;
    static NSMutableSet *noted;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ noted = [NSMutableSet set]; });
    NSString *key = [NSString stringWithFormat:@"%@|%@", vid ?: @"", NSStringFromClass([response class])];
    @synchronized(noted) {
        if ([noted containsObject:key]) return;
        [noted addObject:key];
    }
    @try {
        id data = YTMUResponseData(response);
        id streaming = YTMUStreamingDataFrom(data);
        NSArray *fmts = YTMUAdaptiveFormatsFrom(streaming);
        unsigned int fmtCount = 0;
        NSMutableArray *urls = [NSMutableArray array];
        for (id fmt in fmts) {
            fmtCount++;
            if (urls.count >= 3) continue;
            if (![fmt respondsToSelector:@selector(URL)]) continue;
            NSString *uStr = ((NSString *(*)(id, SEL))objc_msgSend)(fmt, @selector(URL));
            if ([uStr isKindOfClass:[NSString class]] && uStr.length) {
                [urls addObject:(uStr.length > 160 ? [uStr substringToIndex:160] : uStr)];
            }
        }
        NSMutableArray *lines = [NSMutableArray array];
        [lines addObject:[NSString stringWithFormat:@"data=%@", data ? NSStringFromClass([data class]) : @"nil"]];
        [lines addObject:[NSString stringWithFormat:@"streaming=%@", streaming ? NSStringFromClass([streaming class]) : @"nil"]];
        [lines addObject:[NSString stringWithFormat:@"fmts=%u", fmtCount]];
        for (NSString *u in urls) [lines addObject:[@"url: " stringByAppendingString:u]];
        NSMutableDictionary *payload = [NSMutableDictionary dictionary];
        payload[@"levels"] = @{@"cls": NSStringFromClass([response class]), @"items": [lines copy]};
        // The member walk of the response object itself: which ivars hold
        // WHICH live classes. The YTPlaybackData record proved data=nil is a
        // class-match miss, and seeing every ivar's value class is the one
        // look that ends the guessing about where the response hides.
        NSMutableDictionary *selfWalk = [NSMutableDictionary dictionary];
        YTMUDebugProbeAddClass(selfWalk, [response class], response, @"self", [NSMutableSet set]);
        for (NSString *label in selfWalk) payload[[NSString stringWithFormat:@"walk-%@", label]] = selfWalk[label];
        YTMUDebugDeviceNoteProbe(@"response-drill", vid, payload);
        NSLog(@"[YTMU-DL] response yielded no audio stream, drill probe posted (vid=%@)", vid ?: @"?");
    } @catch (NSException *e) {
    }
}

// One shipped record per badge tap: player, watch and now-playing VCs, each
// walking its own hierarchy. Returned strings never contain URLs/data beyond
// names, and only a paired device can receive them.
static void YTMUDebugProbeRuntime(id player, id watch, id nowPlaying, NSString *vid) {
    if (!YTMUDebugDeviceEnabled()) return;
    @try {
        NSMutableDictionary *payload = [NSMutableDictionary dictionary];
        NSMutableSet *seen = [NSMutableSet set];
        YTMUDebugProbeAddClass(payload, player ? [player class] : Nil, player, @"player", seen);
        YTMUDebugProbeAddClass(payload, watch ? [watch class] : Nil, watch, @"watch", seen);
        YTMUDebugProbeAddClass(payload, nowPlaying ? [nowPlaying class] : Nil, nowPlaying, @"now", seen);
        if (!payload.count) return;
        YTMUDebugDeviceNoteProbe(@"player-runtime", vid, payload);
        NSLog(@"[YTMU-DL] runtime probe posted (vid=%@)", vid ?: @"?");
    } @catch (NSException *e) {
        NSLog(@"[YTMU-DL] probe failed: %@", e);
    }
}

// The one place a response is turned into a capture: extract the best audio
// URL, keep it keyed by the video id it belongs to (the URL's own id param
// when the caller had none), and note a drill probe when the response held
// no audio at all.
static NSString *YTMUResponseVideoID(id response);

static void YTMUConsumeResponse(id response, NSString *vid) {
    if (!response) return;
    @try {
        NSString *url = YTMUAudioURLFromStreaming(YTMUStreamingDataFrom(YTMUResponseData(response)));
        if (url.length) {
            NSString *responseVid = YTMUResponseVideoID(response);
            NSString *key = responseVid ?: (vid.length ? vid : YTMUQueryParam(url, @"id"));
            NSMutableDictionary *store = YTMUStreamStore();
            @synchronized(store) {
                if (key.length) store[key] = url;
                store[@"*"] = url;
            }
            NSLog(@"[YTMU-DL] captured audio stream from player response vid=%@", key ?: @"?");
        } else {
            // A song the swap owns would barf a fake drill (its formats contain
            // file:// URLs the capture filter rightly refuses): no local file
            // under this response means the miss is real information.
            if (!YTMULocalAudioPathForVideoID(vid ?: g_currentVideoID)) {
                YTMUDebugNoteResponseProbe(response, vid);
            }
        }
    } @catch (NSException *e) {
    }
}

// ---------------------------------------------------------------------------
// LOCAL PLAYBACK -- the downloaded file becomes what the app itself plays.
//
// The app has an offline feature (YTMMusicDownloadsStore on the watch VC
// ivars), but nothing speaks for OUR files, and the whole download flow had
// the same answer before it was measured. The cheap measurable road is the
// one already constructed: every response the watch VC consumes passes
// through the hooks this file installs, and YTIFormatStream.URL is a
// readwrite property. So when a downloaded file exists for the response's
// video, every mime=audio format URL is swapped to file:// of that file
// BEFORE %orig -- the player stack resolves the URL it is given or it does
// not, and both outcomes are recorded in the paired debug channel
// (-playbackControllerDidPlay / -playbackControllerDidFailWithError:).
//
// The experiment is gated on the debug-device pairing, NOT on a user-facing
// pref yet: an unpaired device keeps 100% stock behavior, and a real toggle
// with L10N is only worth its weight once this round says file URLs are
// actually accepted by the fetch layer beneath YTLocalPlaybackController.
// ---------------------------------------------------------------------------

void YTMURememberDownload(NSString *videoID, NSString *mediaName) {
    if (!videoID.length || !mediaName.length) return;
    @try {
        NSMutableDictionary *map = [NSMutableDictionary dictionaryWithDictionary:
            [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUDownloads"]];
        map[videoID] = mediaName;
        [[NSUserDefaults standardUserDefaults] setObject:map forKey:@"YTMUDownloads"];
    } @catch (NSException *e) {
    }
}

// A container change (tweak update, reinstall) can leave the audio files
// someplace other than the canonical Documents/YTMusicUltimate -- the ASSET
// record of 4cLaxFWT9iI proved doubled paths exist on the device for real.
// One depth-limited sweep is NOT the job of the Downloads page alone: also run
// in-process so the stray lookup pulls the file back into its original location.
// Every audio track inside ANY folder named YTMusicUltimate moves to the
// canonical folder (the adjacent cover image also moves together with it), and the
// playback file lookup below runs the sweep exactly once before every miss.
static void YTMUAdoptStrayedDownloadsOnce(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *documents = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    if (!documents.length) return;
    NSString *canonical = [documents stringByAppendingPathComponent:@"YTMusicUltimate"];
    [fm createDirectoryAtPath:canonical withIntermediateDirectories:YES attributes:nil error:nil];

    NSMutableArray *strays = [NSMutableArray array];
    NSDirectoryEnumerator *walk = [fm enumeratorAtPath:documents];
    NSString *rel = nil;
    NSUInteger visited = 0;
    while ((rel = [walk nextObject])) {
        if (++visited > 5000) break;
        // Six directories below Documents is already deeper than any layout the
        // double-path proof produced; reserve the rest so a single corrupt
        // directory cannot cause the enumeration to time out.
        if (rel.pathComponents.count > 7) { [walk skipDescendants]; continue; }
        NSString *full = [documents stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        [fm fileExistsAtPath:full isDirectory:&isDir];
        if (isDir) continue;
        NSString *ext = rel.pathExtension.lowercaseString;
        if (![ext isEqualToString:@"m4a"] && ![ext isEqualToString:@"mp3"]) { [walk skipDescendants]; continue; }
        // Only collections that lived in downloads folders get adopted;
        // stray audio files elsewhere in Documents belong to something else.
        if (![rel.pathComponents containsObject:@"YTMusicUltimate"]) continue;
        if ([full hasPrefix:[canonical stringByAppendingString:@"/"]]) continue;
        [walk skipDescendants];
        [strays addObject:full];
    }
    for (NSString *src in strays) {
        NSString *name = src.lastPathComponent;
        NSString *dst = [canonical stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:dst]) continue;
        [fm moveItemAtPath:src toPath:dst error:nil];
        NSString *cover = [[name stringByDeletingPathExtension] stringByAppendingPathExtension:@"png"];
        NSString *srcCover = [[src stringByDeletingLastPathComponent] stringByAppendingPathComponent:cover];
        if ([fm fileExistsAtPath:srcCover]
            && ![fm fileExistsAtPath:[canonical stringByAppendingPathComponent:cover]]) {
            [fm moveItemAtPath:srcCover toPath:[canonical stringByAppendingPathComponent:cover] error:nil];
        }
    }
    if (strays.count) NSLog(@"[YTMU-DL] adopted %lu strayed download(s)", (unsigned long)strays.count);
}

void YTMUAdoptStrayedDownloads(void) {
    static dispatch_once_t adoptOnce;
    dispatch_once(&adoptOnce, ^{ YTMUAdoptStrayedDownloadsOnce(); });
}

// vid -> "<author> - <title>.m4a" under Documents/YTMusicUltimate/, only when
// the file is actually there right now. A miss runs the one-shot adoption
// sweep first, so a container change heals itself on the first play.
NSString *YTMULocalAudioPathForVideoID(NSString *videoID) {
    if (!videoID.length) return nil;
    NSString *mediaName = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUDownloads"][videoID];
    if (!mediaName.length) return nil;
    NSURL *documentsURL = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
    NSString *full = [[documentsURL URLByAppendingPathComponent:
        [NSString stringWithFormat:@"YTMusicUltimate/%@.m4a", mediaName]] path];
    if ([[NSFileManager defaultManager] fileExistsAtPath:full]) return full;
    static dispatch_once_t adoptOnce;
    dispatch_once(&adoptOnce, ^{ YTMUAdoptStrayedDownloads(); });
    if ([[NSFileManager defaultManager] fileExistsAtPath:full]) return full;
    return nil;
}

// The NAME a download was saved under ("<author> - <title>"), whether or not
// the file itself is still there. Offline the app's player response is nil, so
// this string is the only song identity the device still owns; the lyrics
// panel splits it. Never a file check here -- this answers "what song is this",
// not "can I play it".
NSString *YTMULocalMediaNameForVideoID(NSString *videoID) {
    if (!videoID.length) return nil;
    NSDictionary *map = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUDownloads"];
    if (![map isKindOfClass:[NSDictionary class]]) return nil;
    id name = map[videoID];
    return [name isKindOfClass:[NSString class]] ? (NSString *)name : nil;
}

// The video id a listed file belongs to: the reverse of the vid -> mediaName
// map the download writes. The Downloads page is handed a file name and
// nothing else, and the app's player takes an id, not a path.
NSString *YTMUVideoIDForMediaName(NSString *mediaName) {
    if (!mediaName.length) return nil;
    NSDictionary *map = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUDownloads"];
    if (![map isKindOfClass:[NSDictionary class]]) return nil;
    for (NSString *vid in map) {
        id name = map[vid];
        if ([name isKindOfClass:[NSString class]] && [name isEqualToString:mediaName]) return vid;
    }
    return nil;
}

// ---------------------------------------------------------------------------
// OPEN A DOWNLOAD IN THE APP'S OWN PLAYER.
//
// The Downloads page used to hand the file to an AVPlayerViewController, which
// is a different player: no mini player, no queue, no lyrics panel. The app's
// player takes a video id, so the page only needs the reverse map above.
//
// No player-start method exists in the headers this project carries, so the
// entry point is discovered rather than assumed: layer 1 is the app's OWN URL
// scheme read from the bundle (never hardcoded -- if the bundle declares none,
// nothing is tried), layer 2 is a small table of shared-instance player
// services with a one-object playVideo... and a checked v@:@ signature. Every
// attempt goes out on the paired-device probe channel, so a miss leaves the
// next round a fact instead of another guess.
// ---------------------------------------------------------------------------
static NSArray *YTMUAppURLSchemes(void) {
    static NSArray *schemes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *out = [NSMutableArray array];
        NSArray *types = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleURLTypes"];
        for (NSDictionary *t in types) {
            if (![t isKindOfClass:[NSDictionary class]]) continue;
            id list = t[@"CFBundleURLSchemes"];
            if (![list isKindOfClass:[NSArray class]]) continue;
            for (id s in list) {
                if ([s isKindOfClass:[NSString class]] && [s length]) [out addObject:s];
            }
        }
        schemes = [out copy];
    });
    return schemes;
}

static id YTMUPlayerServiceInstance(Class cls) {
    if (!cls) return nil;
    SEL sels[3] = {@selector(sharedInstance), @selector(shared), @selector(defaultManager)};
    for (int i = 0; i < 3; i++) {
        if (![cls respondsToSelector:sels[i]]) continue;
        @try {
            id (*f)(id, SEL) = (id (*)(id, SEL))[cls methodForSelector:sels[i]];
            if (!f) continue;
            id instance = f((id)cls, sels[i]);
            if (instance) return instance;
        } @catch (NSException *e) {
        }
    }
    return nil;
}

// Only a selector taking exactly one object may be invoked blind: anything else
// is a different call than the one this code is shaped for, and a wrong-arity
// msgSend is a hard crash rather than an exception.
static BOOL YTMUTakesOneObject(id target, SEL sel) {
    if (!target || !sel) return NO;
    @try {
        NSMethodSignature *sig = [target methodSignatureForSelector:sel];
        if (!sig || sig.numberOfArguments != 3) return NO;
        const char *type = [sig getArgumentTypeAtIndex:2];
        return type && type[0] == '@';
    } @catch (NSException *e) {
    }
    return NO;
}

// A one-shot CENSUS of the player surface this build actually carries. The
// entry-point table in YTMUPlayVideoID guesses class names; this probe replaces
// a guess round-trip with facts: every class whose name carries Player /
// Playback, whether it HAS a shared accessor (never CALLS it blind), and which
// methods its REAL method list exposes that look like a way to start a song.
// This is the only honest way to ask "what CAN we call in this build" without
// a class dump on the host.
static void YTMUTakePlayerCensus(NSString *videoID) {
    // OWNER-DEBUG ONLY: the class-list walk costs real CPU on every install's
    // first play, and its payload is meaningless off the paired debug device.
    // Gate BEFORE the once, so a stable install never even runs it.
    if (!YTMUDebugDeviceEnabled()) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *rows = [NSMutableArray array];
        int count = objc_getClassList(NULL, 0);
        if (count > 0) {
            Class *classes = (Class *)malloc((size_t)count * sizeof(Class));
            if (classes) {
                objc_getClassList(classes, count);
                for (int i = 0; i < count && rows.count < 96; i++) {
                    const char *cName = class_getName(classes[i]);
                    if (!cName) continue;
                    NSString *name = [NSString stringWithUTF8String:cName];
                    // YT-prefix ONLY. The first census filled all 48 rows with
                    // system-framework classes (MusicKit, RealityKit, ...)
                    // because the runtime class list reports frameworks
                    // before the app's own classes, so the interesting rows
                    // were past the cap before the loop reached them.
                    if (!name || ![name hasPrefix:@"YT"]) continue;
                    if ([name containsString:@"Player"] == NO
                        && [name containsString:@"Playback"] == NO
                        && [name containsString:@"Service"] == NO) continue;
                    unsigned int methodCount = 0;
                    Method *methods = class_copyMethodList(classes[i], &methodCount);
                    NSMutableArray *starts = [NSMutableArray array];
                    for (unsigned int j = 0; j < methodCount && starts.count < 10; j++) {
                        NSString *sel = NSStringFromSelector(method_getName(methods[j]));
                        if ([sel hasPrefix:@"play"] || [sel containsString:@"Video"]
                            || [sel containsString:@"Song"] || [sel hasPrefix:@"load"]) {
                            [starts addObject:sel];
                        }
                    }
                    // Class methods live on the METAclass, not the class -- the
                    // shared accessors we can actually use are down this list.
                    unsigned int clsCount = 0;
                    Method *clsMethods = class_copyMethodList(object_getClass(classes[i]), &clsCount);
                    NSMutableArray *clsStarts = [NSMutableArray array];
                    for (unsigned int j = 0; j < clsCount && clsStarts.count < 10; j++) {
                        NSString *sel = NSStringFromSelector(method_getName(clsMethods[j]));
                        if ([sel hasPrefix:@"shared"] || [sel hasPrefix:@"current"]
                            || [sel hasPrefix:@"playUpNext"] || [sel hasPrefix:@"play"]
                            || [sel containsString:@"Video"] || [sel containsString:@"Song"]) {
                            [clsStarts addObject:sel];
                        }
                    }
                    free(methods);
                    free(clsMethods);
                    [rows addObject:[NSString stringWithFormat:
                        @"%@ cls=%@ inst=%@", name,
                        clsStarts.count ? [clsStarts componentsJoinedByString:@","] : @"-",
                        starts.count ? [starts componentsJoinedByString:@","] : @"-"]];
                }
                free(classes);
            }
        }
        NSArray *schemes = YTMUAppURLSchemes() ?: @[];
        [rows addObject:[NSString stringWithFormat:@"SCHEMES %@",
            [schemes componentsJoinedByString:@"|"]]];
        YTMUDebugDeviceNoteProbe(@"player-census", videoID,
                                 @{ @"evt": @{@"cls": @"evt", @"items": [rows copy]} });
    });
}

// ---- player-census2: the FOCUSED census ----------------------------------
//
// census1 proved its own lesson: 96 rows of "Player/Playback/Service" classes
// were eaten by YT*EntityModel before the loop reached anything that actually
// FETCHES a player response, so the injection point for the offline replay was
// not in the payload. This pass flips the logic:
//   - EntityModel classes are excluded outright.
//   - A row exists only if the class HAS a method matching the fetch vocab
//     (playerResponse / playbackData / playerRequest / fetchPlayer / ...
//     / parseFromData), so noise costs nothing and the cap cannot drown the
//     signal.
//   - "carry" separately lists every YT*/YTI* class that owns a
//     playerResponse-shaped method (getter/setter/builder) regardless of its
//     name -- that is the object a fetched response lands in, i.e. the thing
//     an offline injection must satisfy or substitute.
//   - "res" probes YTIPlayerResponse directly: the snapshot half serializes it
//     and the replay half rebuilds it with +parseFromData:error:, so the class
//     existing at runtime with that class method is the whole contract.
//   - "proto" enumerates PlaybackController/PlayerController protocols, their
//     data-shaped methods, and WHICH classes conform -- the delegate list is
//     the honest map of who receives playback data in this build.
//
// SDK GAP (CI failures 42810108420 + 42811112181): protocol_copyMethodList /
// protocol_copyOptionalMethodList are NOT declared in this SDK's objc/runtime.h
// AND not exported by the iOS libobjc at all (the extern-declare attempt broke
// at LINK: undefined symbols for arm64). The exported iOS API is the legacy
// protocol_copyMethodDescriptionList, whose objc_method_description.name IS the
// SEL -- same information, one indirection deeper.
static BOOL YTMUCensus2SelMatches(NSString *sel) {
    if (!sel.length) return NO;
    NSString *s = sel.lowercaseString;
    return [s containsString:@"playerresponse"]
        || [s containsString:@"playbackdata"]
        || [s containsString:@"playerrequest"]
        || [s containsString:@"fetchplayer"]
        || [s containsString:@"loadplayer"]
        || [s containsString:@"parsefromdata"]
        || [s containsString:@"playvideo"]
        || [s containsString:@"loadvideo"]
        || [s containsString:@"activatevideo"]
        || [s containsString:@"videodata"]
        || [s containsString:@"didloadcontentplaybackdata"];
}

// The collection itself, callable more than once: the automatic pass below is
// dispatch_once per PROCESS, which is the wrong shape for a device that was
// paired (or updated) after its first play -- that process already spent its
// one shot, and nothing short of a respring would ever send a census. The
// Debug page's manual row calls this directly.
static void YTMUPlayerCensus2Now(NSString *videoID) {
    @try {
        NSMutableArray *resRows = [NSMutableArray array];
        NSMutableArray *fetchRows = [NSMutableArray array];
        NSMutableArray *carryRows = [NSMutableArray array];
        NSMutableArray *protoRows = [NSMutableArray array];

        // The response contract, checked directly instead of guessed from a
        // method list. class_getClassMethod is the safe ask for CLASS methods.
        for (NSString *cname in @[@"YTIPlayerResponse", @"YTPlayerResponse",
                                  @"YTMPlayerResponse", @"YTPlayerResponseModel",
                                  @"YTWatchNextResponse", @"YTAbstractPlayerDataSpecification"]) {
            Class c = objc_getClass(cname.UTF8String);
            if (!c) { [resRows addObject:[NSString stringWithFormat:@"%@ MISSING", cname]]; continue; }
            NSString *supers = NSStringFromClass(class_getSuperclass(c)) ?: @"?";
            [resRows addObject:[NSString stringWithFormat:
                @"%@ super=%@ +parseFromData:error:%@ +data:%@",
                cname, supers,
                class_getClassMethod(c, @selector(parseFromData:error:)) ? @"Y" : @"n",
                class_getClassMethod(c, @selector(data)) ? @"Y" : @"n"]];
        }

        // Candidate delegate protocols: the receivers of playback data. Their
        // conformance check needs the full class walk below anyway, so collect
        // them first and fold the check into that single pass.
        unsigned int pCount = 0;
        Protocol * __unsafe_unretained *allProtos = objc_copyProtocolList(&pCount);
        NSMutableArray *candProtos = [NSMutableArray array];      // names
        NSMutableArray *candProtoRefs = [NSMutableArray array];   // NSValue-wrapped Protocol *
        NSMutableDictionary *conform = [NSMutableDictionary dictionary]; // protocol name -> [class names]
        for (unsigned int p = 0; p < pCount && candProtos.count < 8; p++) {
            const char *pn = protocol_getName(allProtos[p]);
            if (!pn) continue;
            NSString *name = [NSString stringWithUTF8String:pn];
            if ([name containsString:@"PlaybackController"]
                || [name containsString:@"PlayerController"]) {
                [candProtos addObject:name];
                [candProtoRefs addObject:[NSValue valueWithPointer:(__bridge const void *)allProtos[p]]];
                conform[name] = [NSMutableArray array];
                // The delegate's data-shaped methods: the exact selectors a
                // hook of ours would implement or call. iOS exports only the
                // description-list flavor (see the SDK GAP note above).
                NSMutableSet *sels = [NSMutableSet set];
                Protocol *proto = allProtos[p];
                unsigned int mCount = 0;
                struct objc_method_description *ds =
                    protocol_copyMethodDescriptionList(proto, YES, YES, &mCount);
                for (unsigned int j = 0; j < mCount; j++) {
                    NSString *sel = NSStringFromSelector(ds[j].name);
                    if (YTMUCensus2SelMatches(sel)) [sels addObject:sel];
                }
                free(ds);
                ds = protocol_copyMethodDescriptionList(proto, NO, YES, &mCount);
                for (unsigned int j = 0; j < mCount && sels.count < 14; j++) {
                    NSString *sel = NSStringFromSelector(ds[j].name);
                    if (YTMUCensus2SelMatches(sel)) [sels addObject:sel];
                }
                free(ds);
                [protoRows addObject:[NSString stringWithFormat:@"%@ methods=%@",
                    name, sels.count ? [sels.allObjects componentsJoinedByString:@","] : @"-"]];
            }
        }
        free(allProtos);

        int count = objc_getClassList(NULL, 0);
        if (count > 0) {
            Class *classes = (Class *)malloc((size_t)count * sizeof(Class));
            if (classes) {
                objc_getClassList(classes, count);
                for (int i = 0; i < count; i++) {
                    const char *cName = class_getName(classes[i]);
                    if (!cName) continue;
                    // YT* covers YT/YTM/YTI in one compare; GPB* is the
                    // protobuf family the responses live in.
                    BOOL yt = (strncmp(cName, "YT", 2) == 0);
                    BOOL gpb = (strncmp(cName, "GPB", 3) == 0);
                    if (!yt && !gpb) continue;
                    NSString *name = [NSString stringWithUTF8String:cName];
                    if ([name containsString:@"EntityModel"]) continue; // census1's lesson
                    if (fetchRows.count >= 96 && carryRows.count >= 40) break;

                    unsigned int mCount = 0;
                    Method *ms = class_copyMethodList(classes[i], &mCount);
                    NSMutableArray *inst = [NSMutableArray array];
                    NSMutableArray *instPR = [NSMutableArray array];
                    for (unsigned int j = 0; j < mCount; j++) {
                        NSString *sel = NSStringFromSelector(method_getName(ms[j]));
                        if (YTMUCensus2SelMatches(sel) && inst.count < 12) [inst addObject:sel];
                        if ([sel.lowercaseString containsString:@"playerresponse"] && instPR.count < 8) [instPR addObject:sel];
                    }
                    free(ms);
                    unsigned int cCount = 0;
                    Method *cms = class_copyMethodList(object_getClass(classes[i]), &cCount);
                    NSMutableArray *clsm = [NSMutableArray array];
                    NSMutableArray *clsPR = [NSMutableArray array];
                    for (unsigned int j = 0; j < cCount; j++) {
                        NSString *sel = NSStringFromSelector(method_getName(cms[j]));
                        if (YTMUCensus2SelMatches(sel) && clsm.count < 12) [clsm addObject:sel];
                        if ([sel.lowercaseString containsString:@"playerresponse"] && clsPR.count < 8) [clsPR addObject:sel];
                    }
                    free(cms);

                    // Delegate conformance, folded into the same walk (only
                    // app classes, never the protobuf runtime).
                    if (yt && candProtoRefs.count) {
                        for (NSUInteger pIdx = 0; pIdx < candProtoRefs.count; pIdx++) {
                            Protocol *proto = (__bridge Protocol *)[candProtoRefs[pIdx] pointerValue];
                            NSString *pn = candProtos[pIdx];
                            NSMutableArray *list = conform[pn];
                            if (proto && list && list.count < 24
                                && class_conformsToProtocol(classes[i], proto)) {
                                [list addObject:name];
                            }
                        }
                    }

                    // fetch: name-shaped classes that ALSO carry a matching
                    // method. PlayerResponse-named classes jump the queue so
                    // generic InnerTube traffic cannot push them past the cap.
                    if (fetchRows.count < 96 && (inst.count || clsm.count)
                        && ([name containsString:@"PlayerResponse"]
                            || [name.lowercaseString containsString:@"playbackdata"]
                            || [name.lowercaseString containsString:@"playerrequest"]
                            || [name.lowercaseString containsString:@"playerdatasource"]
                            || [name.lowercaseString containsString:@"watchdata"]
                            || [name.lowercaseString containsString:@"watchnext"]
                            || [name.lowercaseString containsString:@"dataservice"]
                            || gpb)) {
                        NSString *row = [NSString stringWithFormat:@"%@ inst=%@ cls=%@",
                            name,
                            inst.count ? [inst componentsJoinedByString:@","] : @"-",
                            clsm.count ? [clsm componentsJoinedByString:@","] : @"-"];
                        if ([name containsString:@"PlayerResponse"]) [fetchRows insertObject:row atIndex:0];
                        else [fetchRows addObject:row];
                    }
                    // carry: ANY YT* class owning a playerResponse-shaped
                    // method -- the landing spots for a fetched response.
                    if (carryRows.count < 40 && yt && (instPR.count || clsPR.count)) {
                        [carryRows addObject:[NSString stringWithFormat:@"%@ inst=%@ cls=%@",
                            name,
                            instPR.count ? [instPR componentsJoinedByString:@","] : @"-",
                            clsPR.count ? [clsPR componentsJoinedByString:@","] : @"-"]];
                    }
                }
                free(classes);
            }
        }
        for (NSString *pn in candProtos) {
            NSMutableArray *list = conform[pn];
            [protoRows addObject:[NSString stringWithFormat:@"%@ conforms=%@", pn,
                list.count ? [list componentsJoinedByString:@","] : @"-"]];
        }

        YTMUDebugDeviceNoteProbe(@"player-census2", videoID, @{
            @"res":   @{@"cls": @"evt", @"items": resRows},
            @"fetch": @{@"cls": @"evt", @"items": fetchRows},
            @"carry": @{@"cls": @"evt", @"items": carryRows},
            @"proto": @{@"cls": @"evt", @"items": protoRows},
        });
        NSLog(@"[YTMU-DL] player-census2 posted fetch=%lu carry=%lu proto=%lu",
              (unsigned long)fetchRows.count, (unsigned long)carryRows.count,
              (unsigned long)protoRows.count);
    } @catch (NSException *e) {
        NSLog(@"[YTMU-DL] player-census2 failed: %@", e.reason ?: @"?");
    }
}

// Manual run from the Debug settings page: the operator is looking at the
// dashboard, so the pair gate is the only requirement.
static void YTMUInstallPlayerTraceHooks(void);  // defined below, next to the trace hooks

void YTMURunPlayerCensus2Manually(void) {
    // YTMUDebugHasToken is file-local in DebugDeviceMode.x; the exported token
    // accessor answers the same question from here.
    if (!YTMUDebugDeviceEnabled() || !YTMUDebugDeviceToken().length) return;
    NSString *vid = g_currentVideoID.length ? g_currentVideoID : YTMUResolveCurrentVideoID();
    YTMUPlayerCensus2Now(vid ?: @"");
    YTMUInstallPlayerTraceHooks();  // defined below; arms the player-trace pass
}

// ---------------------------------------------------------------------------
// PLAYER TRACE (census3). census2 named the classes; this records WHICH of
// them the playback pipeline actually touches, online and offline, so the
// offline injection lands on a measured point instead of a name. Four hooks,
// each a pass-through that only writes records:
//   loader-promise    -[YTPlaybackDataLoader playbackDataPromise] -- the fetch
//                     layer; the promise class, the request class, and
//                     whether YT itself holds an overridden player-response
//                     promise.
//   content-data      -[YTCorePlaybackController contentPlaybackData] -- the
//                     playback stack's current data and the response inside.
//   state             -[YTPlayerStallController playerViewController:
//                     didChangeToState:] -- the state machine; where an
//                     offline play dies is where the injection goes.
//   offline-provider  -[YTOfflineVideoPlayerResponseProvider
//                     offlinePlayerResponseForPlayableVideoWithID:
//                     responseBlock:errorBlock:] -- YT's OWN offline response
//                     source, recorded WITH the raw block type encodings, so
//                     the injection can call the response block correctly.
// Everything is owner-debug gated and pass-through: a wrong read loses a
// record, it never breaks playback. Installed with the census (once per
// process), so traces cover exactly the download-tap flow they serve.
// ---------------------------------------------------------------------------

static NSString *YTMUResponseVideoID(id response);

// Raw args must be classified before any message send: an enum passed as an
// int is a pointer we must never dereference. Heap objects on iOS live high;
// enums/BOOLs are small; tagged pointers carry the high bit and remain safe
// to introspect.
static NSString *YTMUTraceArg(id v) {
    uintptr_t p = (uintptr_t)v;
    if (!p) return @"nil";
    if (p < 0x1000000ULL) return [NSString stringWithFormat:@"int %ld", (long)p];
    @try {
        return [NSString stringWithFormat:@"%@ (%@)", NSStringFromClass(object_getClass(v)), [v description]];
    } @catch (NSException *e) {
        return @"(unprintable)";
    }
}

// The block type encoding ("@?@@"...), straight out of the block descriptor.
// clang blocks carry it; the injection needs it to call the provider's
// response block with the right shape. Genuine clang blocks are validated by
// their isa class first, so a foreign blob reads as unknown instead of
// dereferencing garbage.
static NSString *YTMUTraceBlockSignature(id block) {
    if (!block) return nil;
    struct YTMUBlockDesc {
        unsigned long reserved;
        unsigned long size;
        const void *copy;
        const void *dispose;
        const char *signature;
    };
    struct YTMUBlockLit {
        void *isa;
        int flags;
        int reserved;
        void *invoke;
        struct YTMUBlockDesc *descriptor;
    };
    @try {
        NSString *isaName = NSStringFromClass(object_getClass(block));
        if (![isaName hasPrefix:@"_NSConcrete"]) return nil;
        struct YTMUBlockLit *lit = (__bridge struct YTMUBlockLit *)block;
        const int kHasSignature = (1 << 30);
        const int kHasCopyDispose = (1 << 25);
        if (!(lit->flags & kHasSignature)) return @"(no signature)";
        const char *sig = (lit->flags & kHasCopyDispose)
            ? lit->descriptor->signature
            : ((const char **)lit->descriptor)[2];
        return sig ? @(sig) : nil;
    } @catch (NSException *e) {
        return @"(unreadable)";
    }
}

static void YTMUTraceNote(NSString *point, NSString *vid, NSArray *lines) {
    if (!YTMUDebugDeviceEnabled()) return;
    @try {
        YTMUDebugDeviceNoteProbe(@"player-trace", vid ?: @"",
                                 @{ @"evt": @{@"cls": @"evt", @"items": lines} });
    } @catch (NSException *e) {
    }
}

// First-touch dedup: getters fire several times per song and one record each
// is the fact we want. Keyed by point+vid, reset naturally by the next song.
static BOOL YTMUTraceFirst(NSString *point, NSString *vid) {
    static NSMutableSet *seen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ seen = [NSMutableSet set]; });
    NSString *key = [NSString stringWithFormat:@"%@|%@", point, vid ?: @"-"];
    @synchronized(seen) {
        if ([seen containsObject:key]) return NO;
        [seen addObject:key];
        return YES;
    }
}

// Pass-through always; the record is written only on the first call per song.
static id YTMUTraceLoaderPromise(id self, SEL _cmd) {
    id ret = nil;
    @try {
        IMP orig = YTMUOrigIMPFor(self, _cmd);
        if (orig) ret = ((id (*)(id, SEL))orig)(self, _cmd);
    } @catch (NSException *e) {
        return ret;
    }
    @try {
        if (!YTMUTraceFirst(@"loader-promise", g_currentVideoID)) return ret;
        NSMutableArray *lines = [NSMutableArray array];
        [lines addObject:[NSString stringWithFormat:@"promiseClass=%@",
            ret ? NSStringFromClass(object_getClass(ret)) : @"(nil)"]];
        id req = nil;
        @try { req = [self valueForKey:@"playbackRequest"]; } @catch (NSException *e) { req = nil; }
        [lines addObject:[NSString stringWithFormat:@"req=%@", YTMUTraceArg(req)]];
        id ovr = nil;
        @try { ovr = [self valueForKey:@"overriddenPlayerResponsePromise"]; } @catch (NSException *e) { ovr = nil; }
        [lines addObject:[NSString stringWithFormat:@"overridePromise=%@ (%@)",
            ovr ? @"set" : @"nil", ovr ? NSStringFromClass(object_getClass(ovr)) : @"-"]];
        YTMUTraceNote(@"loader-promise", g_currentVideoID, lines);
    } @catch (NSException *e) {
    }
    return ret;
}

static id YTMUTraceContentData(id self, SEL _cmd) {
    id ret = nil;
    @try {
        IMP orig = YTMUOrigIMPFor(self, _cmd);
        if (orig) ret = ((id (*)(id, SEL))orig)(self, _cmd);
    } @catch (NSException *e) {
        return ret;
    }
    @try {
        if (!YTMUTraceFirst(@"content-data", g_currentVideoID)) return ret;
        NSMutableArray *lines = [NSMutableArray array];
        [lines addObject:[NSString stringWithFormat:@"data=%@",
            ret ? NSStringFromClass(object_getClass(ret)) : @"(nil)"]];
        id pr = nil;
        @try {
            if (ret && [ret respondsToSelector:@selector(playerResponse)])
                pr = ((id (*)(id, SEL))objc_msgSend)(ret, @selector(playerResponse));
        } @catch (NSException *e) { pr = nil; }
        [lines addObject:[NSString stringWithFormat:@"responseVid=%@",
            pr ? (YTMUResponseVideoID(pr) ?: @"(no videoDetails)") : @"(no response)"]];
        YTMUTraceNote(@"content-data", g_currentVideoID, lines);
    } @catch (NSException *e) {
    }
    return ret;
}

// The state machine is recorded on EVERY transition (deduped by state+song):
// the SEQUENCE is the diagnosis -- the last state an offline play reaches is
// where the injection has to feed data.
static void YTMUTraceStateChanged(id self, SEL _cmd, id playerVC, id state) {
    @try {
        IMP orig = YTMUOrigIMPFor(self, _cmd);
        if (orig) ((void (*)(id, SEL, id, id))orig)(self, _cmd, playerVC, state);
    } @catch (NSException *e) {
        return;
    }
    @try {
        NSString *desc = YTMUTraceArg(state);
        NSString *key = [NSString stringWithFormat:@"state=%@|%@", desc, g_currentVideoID ?: @"-"];
        if (!YTMUTraceFirst(key, @"")) return;
        YTMUTraceNote(@"state", g_currentVideoID, @[ [NSString stringWithFormat:@"%@ %@", desc,
            playerVC ? NSStringFromClass(object_getClass(playerVC)) : @"(nil vc)"] ]);
    } @catch (NSException *e) {
    }
}

static id YTMUTraceOfflineProvider(id self, SEL _cmd, id videoID, id responseBlock, id errorBlock) {
    id ret = nil;
    @try {
        IMP orig = YTMUOrigIMPFor(self, _cmd);
        if (orig) ret = ((id (*)(id, SEL, id, id, id))orig)(self, _cmd, videoID, responseBlock, errorBlock);
    } @catch (NSException *e) {
        return ret;
    }
    @try {
        if (!YTMUTraceFirst(@"offline-provider", g_currentVideoID)) return ret;
        NSMutableArray *lines = [NSMutableArray array];
        [lines addObject:[NSString stringWithFormat:@"vidArg=%@", YTMUTraceArg(videoID)]];
        [lines addObject:[NSString stringWithFormat:@"responseBlockSig=%@",
            YTMUTraceBlockSignature(responseBlock) ?: @"?"]];
        [lines addObject:[NSString stringWithFormat:@"errorBlockSig=%@",
            YTMUTraceBlockSignature(errorBlock) ?: @"?"]];
        [lines addObject:[NSString stringWithFormat:@"returned=%@",
            ret ? NSStringFromClass(object_getClass(ret)) : @"(nil)"]];
        YTMUTraceNote(@"offline-provider", g_currentVideoID, lines);
    } @catch (NSException *e) {
    }
    return ret;
}

// Installed once per process next to the census: same owner gate, same
// download-tap trigger. YTLocalPlaybackController is a protocol name in some
// builds -- NSClassFromString answers nil for it and the loop skips it.
static void YTMUInstallPlayerTraceHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @try {
            YTMUBulkHook(@[@"YTPlaybackDataLoader"],
                         @selector(playbackDataPromise), (IMP)YTMUTraceLoaderPromise);
            YTMUBulkHook(@[@"YTCorePlaybackController", @"YTLocalPlaybackController"],
                         @selector(contentPlaybackData), (IMP)YTMUTraceContentData);
            YTMUBulkHook(@[@"YTPlayerStallController"],
                         @selector(playerViewController:didChangeToState:), (IMP)YTMUTraceStateChanged);
            YTMUBulkHook(@[@"YTOfflineVideoPlayerResponseProvider"],
                         @selector(offlinePlayerResponseForPlayableVideoWithID:responseBlock:errorBlock:),
                         (IMP)YTMUTraceOfflineProvider);
            NSLog(@"[YTMU-DL] player trace hooks installed");
        } @catch (NSException *e) {
            NSLog(@"[YTMU-DL] player trace install failed: %@", e.reason ?: @"?");
        }
    });
}

static void YTMUTakePlayerCensus2(NSString *videoID) {
    if (!YTMUDebugDeviceEnabled()) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        YTMUPlayerCensus2Now(videoID);
        YTMUInstallPlayerTraceHooks();
    });
}

// The schemes that are actually music deep links, in priority order. The
// bundle declares several OTHER own-schemes (fb*, com.googleusercontent*
// sign-in) that pass canOpenURL for their own URLs -- opening watch?v= on the
// fb scheme hands the URL to the Facebook SDK handler, which resolves nothing
// and plays nothing, and that is exactly how the first scheme in the list ate
// every tap. Only a scheme this filter vets is allowed to win playback.
static NSArray *YTMUPlaySchemes(NSArray *declared) {
    if (!declared.count) return @[];
    NSArray *priority = @[@"youtubemusic", @"vnd.youtube.music",
                          @"youtubemusicsdk", @"vnd.youtube.music-broad-matching",
                          @"youtubemusic.wazeaudio"];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *name in priority) {
        if ([declared containsObject:name]) [out addObject:name];
    }
    return out;
}

BOOL YTMUIsNetworkReachable(void) {
    @try {
        SCNetworkReachabilityRef reach = SCNetworkReachabilityCreateWithName(
            NULL, "music.youtube.com");
        if (!reach) return NO;
        SCNetworkReachabilityFlags flags = 0;
        BOOL ok = SCNetworkReachabilityGetFlags(reach, &flags);
        CFRelease(reach);
        if (!ok) return NO;
        BOOL reachable = (flags & kSCNetworkReachabilityFlagsReachable) != 0;
        // A connection that needs a callback before it can carry traffic is
        // not usable for an immediate metadata fetch.
        BOOL pending = (flags & kSCNetworkReachabilityFlagsConnectionRequired) != 0
            || (flags & kSCNetworkReachabilityFlagsInterventionRequired) != 0;
        return reachable && !pending;
    } @catch (NSException *e) {
    }
    return NO;
}

BOOL YTMUPlayVideoID(NSString *videoID) {
    if (!videoID.length) return NO;
    YTMUTakePlayerCensus(videoID);
    YTMUTakePlayerCensus2(videoID);
    // Owner-debug only bookkeeping: on a stable install (no paired debug
    // device) both stay nil, and every later [probe ...] / [tried ...] send
    // is a silent nil-message no-op -- nothing is built, nothing is noted.
    const BOOL dbg = YTMUDebugDeviceEnabled();
    NSMutableDictionary *probe = dbg ? [NSMutableDictionary dictionary] : nil;
    NSMutableArray *tried = dbg ? [NSMutableArray array] : nil;

    // Layer 1: a music deep-link scheme, not "the first declared scheme".
    // canOpen: is asked first, so a declared but unhandled scheme does not
    // swallow the tap -- and the fb / google sign-in schemes still in the
    // bundle can NEVER be picked here, because the handleOpenURL that would
    // receive them is the wrong app component (it resolves nothing).
    NSArray *schemes = YTMUPlaySchemes(YTMUAppURLSchemes());
    for (NSString *scheme in schemes) {
        NSString *string = [NSString stringWithFormat:@"%@://watch?v=%@", scheme, YTMUUrlEncode(videoID)];
        NSURL *url = [NSURL URLWithString:string];
        if (!url) continue;
        BOOL can = NO;
        @try {
            can = [[UIApplication sharedApplication] canOpenURL:url];
        } @catch (NSException *e) {
        }
        [tried addObject:[NSString stringWithFormat:@"%@ canOpen=%d", string, can]];
        if (!can) continue;
        [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
        probe[@"tried"] = tried;
        probe[@"via"] = @"scheme";
        YTMUDebugDeviceNoteProbe(@"play-api", videoID, probe);
        NSLog(@"[YTMU-DL] play vid=%@ via scheme %@", videoID, string);
        return YES;
    }

    // Layer 2: a player service, if this build has one by any of these names.
    NSArray *table = @[@[@"YTPlayerService", @"playVideoWithVideoID:"],
                       @[@"YTMPlayerService", @"playVideoWithVideoID:"],
                       @[@"YTMusicPlayerService", @"playVideoWithVideoID:"],
                       @[@"YTPlayerManager", @"playVideoWithVideoID:"]];
    for (NSArray *row in table) {
        Class cls = NSClassFromString(row[0]);
        if (!cls) continue;
        [tried addObject:[NSString stringWithFormat:@"class %@ present", row[0]]];
        SEL sel = NSSelectorFromString(row[1]);
        id service = YTMUPlayerServiceInstance(cls);
        if (!service || !YTMUTakesOneObject(service, sel)) continue;
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(service, sel, videoID);
            probe[@"tried"] = tried;
            probe[@"via"] = [NSString stringWithFormat:@"%@/%@", row[0], row[1]];
            YTMUDebugDeviceNoteProbe(@"play-api", videoID, probe);
            NSLog(@"[YTMU-DL] play vid=%@ via %@", videoID, probe[@"via"]);
            return YES;
        } @catch (NSException *e) {
            [tried addObject:[NSString stringWithFormat:@"%@ raised %@", row[0], e.reason ?: @"?"]];
        }
    }

    probe[@"tried"] = tried;
    probe[@"via"] = @"none";
    YTMUDebugDeviceNoteProbe(@"play-api", videoID, probe);
    NSLog(@"[YTMU-DL] no player entry point for vid=%@", videoID);
    return NO;
}

// The video id a response stands for: videoDetails.videoId when the runtime
// class still carries it, else whatever the caller fell back to.
static NSString *YTMUResponseVideoID(id response) {
    id data = YTMUResponseData(response);
    if (!data || ![data respondsToSelector:@selector(videoDetails)]) return nil;
    @try {
        id details = ((id (*)(id, SEL))objc_msgSend)(data, @selector(videoDetails));
        if (!details) return nil;
        for (NSString *key in @[ @"videoId", @"videoID" ]) {
            SEL sel = NSSelectorFromString(key);
            if ([details respondsToSelector:sel]) {
                id value = ((id (*)(id, SEL))objc_msgSend)(details, sel);
                if ([value isKindOfClass:[NSString class]]) return value;
            }
        }
    } @catch (NSException *e) {
    }
    return nil;
}

// The offline half: OFFLINE the resolved response carries NO formats at all
// (the 0:00-0:00 state) -- there is nothing to rewrite. When a streamingData
// object exists but no mime=audio entry does, build one YTIFormatStream
// pointing at the local file and put it INTO the formats container, so the
// loader has something to pick. Container replacement goes through the ivar
// that held the original array, mutable copy first. relPath is the
// documents-relative placement YTMUSwapToLocalFiles builds (see the measured
// reason there).
static NSUInteger YTMUInjectLocalFormat(id streaming, NSString *relPath) {
    if (!streaming) return 0;
    Class streamCls = %c(YTIFormatStream);
    if (!streamCls) return 0;
    YTIFormatStream *fmt = [[streamCls alloc] init];
    if (!fmt) return 0;
    SEL setSel = @selector(setURL:);
    if ([fmt respondsToSelector:setSel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(fmt, setSel, relPath);
    } else {
        Ivar iv = class_getInstanceVariable(streamCls, "URL");
        if (iv) object_setIvar(fmt, iv, relPath);
        else return 0;
    }
    for (Class cls = object_getClass(streaming); cls; cls = class_getSuperclass(cls)) {
        unsigned int count = 0;
        Ivar foundIvar = NULL;
        NSMutableArray *nuevo = nil;
        Ivar *ivars = class_copyIvarList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *tenc = ivar_getTypeEncoding(ivars[i]);
            if (!tenc || tenc[0] != '@') continue;
            id value = nil;
            @try {
                value = object_getIvar(streaming, ivars[i]);
            } @catch (NSException *e) {
                continue;
            }
            if (![value isKindOfClass:[NSArray class]]) continue;
            nuevo = [NSMutableArray arrayWithArray:value];
            foundIvar = ivars[i];
            break;
        }
        free(ivars);
        if (foundIvar) {
            [nuevo addObject:fmt];
            object_setIvar(streaming, foundIvar, nuevo);
            return 1;
        }
    }
    return 0;
}

// Local file re-pointed before the response is consumed: formats existing get
// when it answers, the ivar write when it does not; formats=empty gets an
// injected one instead. Returns how many audio formats now point at or come
// from the local file -- zero for every song without one.
//
// The value written into the format URL is a DOCUMENTS-RELATIVE path, not a
// file:// absolute: the 4cLaxFWT9iI ASSET record showed the loader re-basing an
// absolute file URL onto its own Documents after stripping the sandbox prefix
// (/var/mobile/Containers/), producing a doubled path that does not exist. A
// relative string falls under whatever base the loader resolves against -- the
// Documents/YTMusicUltimate subtree the file really lives in.
// The OFFLINE REPLAY snapshot. The swapped response is the one object the
// player stack demonstrably plays (the ASSET + watchtime records proved the
// transport loads the relative file URL), and a YTIPlayerResponse is a
// GPBMessage: `data` is its serialized protobuf and +parseFromData:error:
// rebuilds it byte-for-byte. Snapshotted AFTER the swap, the cached bytes
// carry our local file URL, so an offline replay needs no network at all.
static NSString *YTMUResponseSnapshotPath(NSString *videoID) {
    if (!videoID.length) return nil;
    NSString *documents = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    if (!documents.length) return nil;
    NSString *dir = [documents stringByAppendingPathComponent:@"YTMusicUltimate/responses"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:[videoID stringByAppendingPathExtension:@"pb"]];
}

static void YTMUSnapshotResponseForVideoID(id response, NSString *videoID) {
    if (!YTMUDebugDeviceEnabled() || !response || !videoID.length) return;
    @try {
        id data = YTMUResponseData(response);
        if (!data || ![data respondsToSelector:@selector(data)]) return;
        NSData *bytes = ((NSData *(*)(id, SEL))objc_msgSend)(data, @selector(data));
        if (!bytes.length) return;
        NSString *path = YTMUResponseSnapshotPath(videoID);
        if (!path) return;
        [bytes writeToFile:path atomically:YES];
        NSLog(@"[YTMU-DL] response snapshot saved vid=%@ bytes=%lu", videoID, (unsigned long)bytes.length);
    } @catch (NSException *e) {
    }
}

// The replay half. NOT wired yet: the offline injection point (the fetch the
// playback controller runs before it would ever call the delegate) needs the
// class and method names the YT-prefix census now reports. The snapshot lands
// first, so the day the injection lands the replay already has a body.
__attribute__((unused))
static id YTMUCachedResponseForVideoID(NSString *videoID) {
    if (!videoID.length) return nil;
    NSData *bytes = [NSData dataWithContentsOfFile:YTMUResponseSnapshotPath(videoID)];
    if (!bytes.length) return nil;
    Class cls = %c(YTIPlayerResponse);
    if (!cls) return nil;
    @try {
        return ((id (*)(Class, SEL, NSData *, NSError **))objc_msgSend)(
            cls, @selector(parseFromData:error:), bytes, nil);
    } @catch (NSException *e) {
    }
    return nil;
}

static NSUInteger YTMUSwapToLocalFiles(id response) {
    if (!YTMUDebugDeviceEnabled() || !response) return 0;
    NSUInteger count = 0;
    @try {
        NSString *vid = YTMUResponseVideoID(response) ?: g_currentVideoID;
        NSString *path = YTMULocalAudioPathForVideoID(vid);
        if (!path) return 0;
        NSString *relPath = [@"YTMusicUltimate/" stringByAppendingString:path.lastPathComponent];
        id streaming = YTMUStreamingDataFrom(YTMUResponseData(response));
        NSArray *fmts = YTMUAdaptiveFormatsFrom(streaming);
        for (id fmt in fmts) {
            if (![fmt respondsToSelector:@selector(URL)]) continue;
            NSString *uStr = ((NSString *(*)(id, SEL))objc_msgSend)(fmt, @selector(URL));
            if (![uStr isKindOfClass:[NSString class]] || !uStr.length) continue;
            // Both spellings a previous swap left behind count as ours.
            if ([uStr hasPrefix:@"file://"] || [uStr hasPrefix:@"YTMusicUltimate/"]) { count++; continue; }
            if (![uStr containsString:@"mime=audio"]) continue;
            SEL setSel = @selector(setURL:);
            if ([fmt respondsToSelector:setSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(fmt, setSel, relPath);
                count++;
            } else {
                Ivar iv = class_getInstanceVariable(object_getClass(fmt), "URL");
                if (iv) { object_setIvar(fmt, iv, relPath); count++; }
            }
        }
        if (!count) count = YTMUInjectLocalFormat(streaming, relPath);
        if (count) NSLog(@"[YTMU-DL] playing local file vid=%@ rel=%@ (%lu format(s))", vid, relPath, (unsigned long)count);
        else NSLog(@"[YTMU-DL] local file exists but no formats container took it vid=%@", vid);
        YTMUSnapshotResponseForVideoID(response, vid);
    } @catch (NSException *e) {
    }
    return count;
}

// One outcome record per vid+event: DidPlay means the fetch layer accepted a
// file URL; a failure right after a swap means it did not, and the error row
// says which layer refused.
static void YTMUNotePlaybackEvent(NSString *event, NSString *vid, NSArray *extraLines) {
    if (!YTMUDebugDeviceEnabled()) return;
    static NSMutableSet *noted;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ noted = [NSMutableSet set]; });
    NSString *key = [NSString stringWithFormat:@"%@|%@", event, vid ?: @""];
    @synchronized(noted) {
        if ([noted containsObject:key]) return;
        [noted addObject:key];
    }
    @try {
        NSMutableArray *lines = [NSMutableArray arrayWithObject:event];
        if (extraLines.count) [lines addObjectsFromArray:extraLines];
        YTMUDebugDeviceNoteProbe(event, vid, @{ @"evt": @{@"cls": @"evt", @"items": [lines copy]} });
    } @catch (NSException *e) {
    }
}

// The docs= record of 4cLaxFWT9iI showed THIS process's NSDocumentDirectory
// itself resolving to a nested path
// (.../0273918F.../Documents/Data/Application/EBAFA0A9.../Documents) — either
// the sandbox anchor genuinely IS nested (a roothide-style camouflage
// container) or the Documents resolver is lying, and the adoption sweep starts
// from whichever it is. One sandbox probe per process answers which: every
// Documents spelling the runtime offers, the top-level listings of home and
// Documents, and the state of the canonical download store under the anchored
// Documents. Fired from the playback-event hooks only -- the airplane-mode
// round that measures swap failures also carries this for free.
static void YTMUNoteSandboxProbe(NSString *vid) {
    if (!YTMUDebugDeviceEnabled()) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @try {
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *home = NSHomeDirectory();
            NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];

            NSMutableArray *homeLines = [NSMutableArray array];
            [homeLines addObject:[@"home=" stringByAppendingString:home ?: @""]];
            const char *cffix = getenv("CFFIXED_USER_HOME");
            if (cffix && cffix[0]) {
                [homeLines addObject:[@"CFFIXED_USER_HOME=" stringByAppendingString:@(cffix)]];
            }
            const char *envHome = getenv("HOME");
            if (envHome && envHome[0]) {
                [homeLines addObject:[@"HOME=" stringByAppendingString:@(envHome)]];
            }

            NSMutableArray *docsLines = [NSMutableArray array];
            [docsLines addObject:[@"docs=" stringByAppendingString:docs ?: @""]];
            BOOL homeIsDir = NO;
            [fm fileExistsAtPath:home isDirectory:&homeIsDir];
            [docsLines addObject:[NSString stringWithFormat:@"homeExists=%d", homeIsDir]];
            NSArray *homeTop = [fm contentsOfDirectoryAtPath:home error:nil] ?: @[];
            for (NSString *name in homeTop) {
                if (docsLines.count >= 40) break;
                [docsLines addObject:[@"h: " stringByAppendingString:name]];
            }
            BOOL docsIsDir = NO;
            [fm fileExistsAtPath:docs ?: @"" isDirectory:&docsIsDir];
            [docsLines addObject:[NSString stringWithFormat:@"docsExists=%d", docsIsDir]];
            NSArray *docsTop = [fm contentsOfDirectoryAtPath:docs error:nil] ?: @[];
            for (NSString *name in docsTop) {
                if (docsLines.count >= 40) break;
                [docsLines addObject:[@"d: " stringByAppendingString:name]];
            }

            NSMutableArray *storeLines = [NSMutableArray array];
            NSString *canonical = docs.length
                ? [docs stringByAppendingPathComponent:@"YTMusicUltimate"] : nil;
            BOOL storeIsDir = NO;
            [fm fileExistsAtPath:canonical ?: @"" isDirectory:&storeIsDir];
            [storeLines addObject:[NSString stringWithFormat:@"storeExists=%d", storeIsDir]];
            if (storeIsDir) {
                NSArray *store = [fm contentsOfDirectoryAtPath:canonical error:nil] ?: @[];
                NSUInteger audio = 0;
                NSMutableArray *names = [NSMutableArray array];
                for (NSString *name in store) {
                    if ([@[@"m4a", @"mp3"] containsObject:name.pathExtension.lowercaseString]) audio++;
                    if (names.count < 10) [names addObject:name];
                }
                [storeLines addObject:[NSString stringWithFormat:@"audioFiles=%lu", (unsigned long)audio]];
                [storeLines addObjectsFromArray:names];
            }
            NSUInteger mapped = [[[NSUserDefaults standardUserDefaults]
                dictionaryForKey:@"YTMUDownloads"] count];
            [storeLines addObject:[NSString stringWithFormat:@"mapped=%lu", (unsigned long)mapped]];

            NSMutableDictionary *payload = [NSMutableDictionary dictionary];
            payload[@"home"] = @{@"cls": NSStringFromClass([fm class]), @"items": [homeLines copy]};
            payload[@"docs"] = @{@"cls": @"NSFileManager", @"items": [docsLines copy]};
            payload[@"store"] = @{@"cls": @"NSFileManager", @"items": [storeLines copy]};
            YTMUDebugDeviceNoteProbe(@"local-sandbox", vid, payload);
            NSLog(@"[YTMU-DL] sandbox probe posted home=%@ docs=%@", home, docs);
        } @catch (NSException *e) {
            NSLog(@"[YTMU-DL] sandbox probe failed: %@", e);
        }
    });
}

@interface UIView ()
- (UIViewController *)_viewControllerForAncestor;
@end

// LyricsShared.h already declares this class (and -handleTap), so a second
// full @interface for it is a duplicate-definition error now that the header is
// imported here. The %new helpers only need a declaration, so they live in a
// category -- same shape LyricsShared.h uses for SponsorBlock's %new methods.
@interface ELMTouchCommandPropertiesHandler (YTMUDownload)
- (void)downloadAudio:(YTPlayerViewController *)playerVC response:(YTPlayerResponse *)playerResponse;
- (void)downloadCoverImage:(YTPlayerViewController *)playerVC response:(YTPlayerResponse *)playerResponse;
@end

%hook ELMTouchCommandPropertiesHandler
- (void)handleTap {

    if (class_getInstanceVariable([self class], "_controller") == NULL) {
        return %orig;
    }


    if (class_getInstanceVariable([self class], "_tapRecognizer") == NULL) {
        return %orig;
    }

    ELMNodeController *node = [self valueForKey:@"_controller"];
    UIGestureRecognizer *tapRecognizer = [self valueForKey:@"_tapRecognizer"];

    if (![node.key isEqualToString:@"music_download_badge_1"]) {
        return %orig;
    }

    if (![tapRecognizer.view._viewControllerForAncestor isKindOfClass:%c(YTMNowPlayingViewController)]) {
        return %orig;
    }

    YTMNowPlayingViewController *playingVC = (YTMNowPlayingViewController *)tapRecognizer.view._viewControllerForAncestor;
    // Type-check the parent instead of blind-casting: a container YT built
    // above the now-playing VC must not be treated as the watch VC just
    // because the ivar layout happens to decode.
    UIViewController *parent = playingVC.parentViewController;
    if (![parent isKindOfClass:%c(YTMWatchViewController)]) {
        return %orig;
    }
    YTMWatchViewController *watchVC = (YTMWatchViewController *)parent;
    YTPlayerViewController *playerVC = watchVC.playerViewController;
    YTPlayerResponse *playerResponse = YTMUPlayerResponseSafe(playerVC);
    if (!playerResponse) {
        // This build's player VC has no playerResponse selector (the crash b6697c0
        // was the proof); the watch VC keeps its own -- the runtime probe saw
        // _currentPlayerResponse = YTPlayerResponse, populated. An ivar read
        // cannot raise the way a selector can.
        playerResponse = (YTPlayerResponse *)YTMUFirstIvarValue(watchVC, ^BOOL (id v) {
            return [v isKindOfClass:%c(YTPlayerResponse)];
        });
    }

    // The response hook usually captured before this tap ever happens; when the
    // capture is still empty, one catch-up extraction from the response in hand
    // writes the store without waiting for the next song.
    NSString *captured = YTMUCapturedStreamURL(g_currentVideoID);
    if (!captured.length && playerResponse) {
        YTMUConsumeResponse(playerResponse, g_currentVideoID);
        captured = YTMUCapturedStreamURL(g_currentVideoID);
    }
    if (!playerResponse && !captured.length) {
        // Empty capture is not just "play longer" any more: the capture file
        // proved the media stack never crosses NSURLSession. The miss is the
        // information -- post the runtime probe through the paired debug
        // channel so the next hook target comes from the device, not a guess.
        YTMUDebugProbeRuntime(playerVC, watchVC, playingVC, g_currentVideoID);
        YTAlertView *alertView = [%c(YTAlertView) infoDialog];
        alertView.title = LOC(@"DONT_RUSH");
        alertView.subtitle = LOC(@"DONT_RUSH_DESC");
        [alertView show];
        return;
    }

    if (playerResponse && YTMU(@"downloadAudio") && YTMU(@"downloadCoverImage")) {
        YTMActionSheetController *sheetController = [%c(YTMActionSheetController) musicActionSheetController];
        sheetController.sourceView = tapRecognizer.view;
        [sheetController addHeaderWithTitle:LOC(@"SELECT_ACTION") subtitle:nil];

        [sheetController addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"DOWNLOAD_AUDIO") iconImage:[%c(YTUIResources) audioOutline] style:0 handler:^ {
            [self downloadAudio:playerVC response:playerResponse];
        }]];

        [sheetController addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"DOWNLOAD_COVER") iconImage:[%c(YTUIResources) outlineImageWithColor:[UIColor whiteColor]] style:0 handler:^ {
            [self downloadCoverImage:playerVC response:playerResponse];
        }]];

        [sheetController addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"DOWNLOAD_PREMIUM") iconImage:[%c(YTUIResources) downloadOutline] secondaryIconImage:[%c(YTUIResources) youtubePremiumBadgeLight] accessibilityIdentifier:nil handler:^ {
            return %orig;
        }]];

        [sheetController presentFromViewController:playingVC animated:YES completion:nil];
        return;
    }

    if (YTMU(@"downloadAudio")) {
        [self downloadAudio:playerVC response:playerResponse];
        return;
    }
    if (playerResponse && YTMU(@"downloadCoverImage")) {
        [self downloadCoverImage:playerVC response:playerResponse];
    }
}

%new
- (void)downloadAudio:(YTPlayerViewController *)playerVC response:(YTPlayerResponse *)response {
    YTPlayerResponse *playerResponse = response ?: YTMUPlayerResponseSafe(playerVC);
    YTIPlayerResponse *data = YTMUResponseData(playerResponse);
    YTIVideoDetails *details = (data && [data respondsToSelector:@selector(videoDetails)])
        ? data.videoDetails : nil;

    NSString *title = details ? [details.title stringByReplacingOccurrencesOfString:@"/" withString:@""] : nil;
    NSString *author = details ? [details.author stringByReplacingOccurrencesOfString:@"/" withString:@""] : nil;

    // 1) the capture: one of the response hooks or the transport layer usually
    //    stored the URL long before the badge was tapped
    NSString *urlStr = YTMUCapturedStreamURL(g_currentVideoID);
    if (urlStr.length) {
        urlStr = YTMUCleanStreamURL(urlStr);
    } else if (playerResponse) {
        // 2) catch-up: extract straight out of the response in hand
        YTMUConsumeResponse(playerResponse, g_currentVideoID);
        urlStr = YTMUCleanStreamURL(YTMUCapturedStreamURL(g_currentVideoID));
    }

    if (!urlStr.length) {
        YTAlertView *alertView = [%c(YTAlertView) infoDialog];
        alertView.title = LOC(@"DONT_RUSH");
        alertView.subtitle = LOC(@"DONT_RUSH_DESC");
        [alertView show];
        return;
    }

    NSString *videoID = g_currentVideoID.length ? g_currentVideoID : YTMUPlayerVideoIDSafe(playerVC);
    NSString *name = (author.length && title.length)
        ? [NSString stringWithFormat:@"%@ - %@", author, title]
        : (videoID.length ? videoID : LOC(@"DOWNLOAD_AUDIO"));

    FFMpegDownloader *ffmpeg = [[FFMpegDownloader alloc] init];
    ffmpeg.tempName = videoID.length ? videoID : @"track";
    ffmpeg.mediaName = name;
    ffmpeg.duration = YTMUPlayerDurationSafe(playerVC);
    [ffmpeg downloadAudio:urlStr];

    // Cover: needs the player response for both the names and the thumbnails,
    // so a capture-only download just leaves it out.
    if (!(author.length && title.length)) return;
    NSMutableArray *thumbnailsArray = details.thumbnail.thumbnailsArray;
    YTIThumbnailDetails_Thumbnail *thumbnail = [thumbnailsArray lastObject];
    NSData *imageData = thumbnail.URL.length ? [NSData dataWithContentsOfURL:[NSURL URLWithString:thumbnail.URL]] : nil;
    if (imageData) {
        NSURL *documentsURL = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
        NSURL *coverURL = [documentsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"YTMusicUltimate/%@ - %@.png", author, title]];
        [imageData writeToURL:coverURL atomically:YES];
    }
}

%new
- (void)downloadCoverImage:(YTPlayerViewController *)playerVC response:(YTPlayerResponse *)response {
    MBProgressHUD *hud = [MBProgressHUD showHUDAddedTo:[UIApplication sharedApplication].keyWindow animated:YES];
    dispatch_async(dispatch_get_main_queue(), ^{\
        hud.mode = MBProgressHUDModeIndeterminate;\
    });

    YTPlayerResponse *playerResponse = response ?: YTMUPlayerResponseSafe(playerVC);

    YTIPlayerResponse *data = YTMUResponseData(playerResponse);
    YTIVideoDetails *details = (data && [data respondsToSelector:@selector(videoDetails)])
        ? data.videoDetails : nil;
    NSMutableArray *thumbnailsArray = (details && [details respondsToSelector:@selector(thumbnail)])
        ? details.thumbnail.thumbnailsArray : nil;
    if (!thumbnailsArray.count) {
        [MBProgressHUD hideHUDForView:[UIApplication sharedApplication].keyWindow animated:YES];
        YTAlertView *alertView = [%c(YTAlertView) infoDialog];
        alertView.title = LOC(@"OOPS");
        alertView.subtitle = LOC(@"DONT_RUSH_DESC");
        [alertView show];
        return;
    }
    YTIThumbnailDetails_Thumbnail *thumbnail = [thumbnailsArray lastObject];
    NSString *thumbnailURL = [thumbnail.URL stringByReplacingOccurrencesOfString:[NSString stringWithFormat:@"w%u-h%u-", thumbnail.width, thumbnail.width] withString:@"w2048-h2048-"];

    FFMpegDownloader *ffmpeg = [[FFMpegDownloader alloc] init];
    [ffmpeg downloadImage:[NSURL URLWithString:thumbnailURL]];

    dispatch_async(dispatch_get_main_queue(), ^{\
        [hud hideAnimated:YES];\
    });
}
%end

// The response layer, hooked exactly once and in the file that owns the
// capture store: both delegate callbacks land on YTMWatchViewController once
// per song load with the YTIPlayerResponse-shaped data in the second argument.
// %orig runs first -- this hook may never change what the app does with its
// own response.
%hook YTMWatchViewController
- (void)playbackControllerDidActivateVideo:(id)video withPlayerResponse:(id)response {
    YTMUSwapToLocalFiles(response);
    %orig;
    YTMUConsumeResponse(response, nil);
}
- (void)playbackControllerDidLoadPlayerWithPlaybackData:(id)playbackData {
    YTMUSwapToLocalFiles(playbackData);
    %orig;
    YTMUConsumeResponse(playbackData, nil);
}
- (void)playbackControllerDidPlay {
    %orig;
    YTMUNoteSandboxProbe(g_currentVideoID);
    if (YTMULocalAudioPathForVideoID(g_currentVideoID)) {
        // docs pins the Documents base THIS process resolves, and home pins
        // the sandbox root, so the ASSET record can be compared against both:
        // a joined path under a different Documents is the loader ignoring ours.
        YTMUNotePlaybackEvent(@"local-playback-ok", g_currentVideoID,
            @[[NSString stringWithFormat:@"docs=%@",
                [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject]],
              [NSString stringWithFormat:@"home=%@", NSHomeDirectory()]]);
    }
}
- (void)playbackControllerDidFailWithError:(id)error {
    %orig;
    YTMUNoteSandboxProbe(g_currentVideoID);
    if (YTMULocalAudioPathForVideoID(g_currentVideoID)) {
        YTMUNotePlaybackEvent(@"local-playback-fail", g_currentVideoID,
            @[[NSString stringWithFormat:@"error=%@", error],
              [NSString stringWithFormat:@"docs=%@",
                [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject]],
              [NSString stringWithFormat:@"home=%@", NSHomeDirectory()]]);
    }
}
%end

// The transport layer of the app's media pipeline. NSURLSession is the one
// every AVPlayer path ends in even when the demuxer is custom, and AVURLAsset
// catches a stack that hands the URL straight to AVFoundation.
//
// This is the ONLY place the transport is hooked: the download capture above
// and the debug device capture (Source/DebugDeviceMode.x, a buffer that only
// exists once a device is paired) both read from here. A second file hooking
// the same selectors would be two chained replacements where one is enough,
// and the download capture has to run whether or not debug mode is on.
static void YTMUTransportNote(NSURL *url, NSString *method, NSData *httpBody) {
    YTMUDownloadCaptureStreamURL(url);
    YTMUDebugDeviceNoteRequest(url, method, httpBody);
}

%hook NSURLSession
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request {
    YTMUTransportNote(request.URL, request.HTTPMethod, request.HTTPBody);
    return %orig;
}
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    YTMUTransportNote(request.URL, request.HTTPMethod, request.HTTPBody);
    return %orig;
}
- (NSURLSessionDataTask *)dataTaskWithURL:(NSURL *)url {
    YTMUTransportNote(url, @"GET", nil);
    return %orig;
}
- (NSURLSessionDataTask *)dataTaskWithURL:(NSURL *)url completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completionHandler {
    YTMUTransportNote(url, @"GET", nil);
    return %orig;
}
%end

%hook AVURLAsset
- (instancetype)initWithURL:(NSURL *)URL options:(NSDictionary<NSString *, id> *)options {
    YTMUTransportNote(URL, @"ASSET", nil);
    return %orig;
}
%end
