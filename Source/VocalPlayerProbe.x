// Sing renders separate PCM off-thread and follows the original player's
// media clock. Never install a render tap or pause the master clock.
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import "LyricsShared.h"
#import "VocalSeparation.h"

static NSMutableSet<NSString *> *YTMUSingProbeEvents;
static NSHashTable<AVPlayer *> *sPlayers;
static __weak AVPlayer *sOriginal;
static BOOL sPreviousMute;
static AVAudioPlayer *sStem;
static NSString *sTrack, *sStatus;
static NSInteger sMode, sPlayingWindow = -1;
static NSUInteger sGeneration;
static BOOL sRendering;
static NSMutableDictionary<NSNumber *, NSData *> *sWindows;
static NSTimeInterval sRetryAfter;
static NSString *sTestVid;
static double sTestDeadline, sTestStartBy;
static YTMUVocalSeparationMode sTestMode;
static double sTestNextPlayerLog;

static double YTMUSingVideoTime(void) {
    return [g_activePlayer respondsToSelector:@selector(currentVideoMediaTime)] ? [g_activePlayer currentVideoMediaTime] : g_currentPlaybackTime;
}

// Server Sing playback: ONE shared continuous bar. The original player is
// paused (confirmed by a stable position) and a single AVPlayer streams
// whichever stem the mode asks for; switching modes swaps the item on the
// same player at the current position (no restart, no gap). Seeks and a
// play press on the original realign it. Normal mode restores the original.
static AVPlayer *sRemote;
static NSString *sRemoteVid, *sRemoteStatus;
static NSInteger sRemoteMode = -1;
static NSString *sRemoteURL;
static BOOL sRemotePausedByUs;
static BOOL sRemoteUserPaused;
static double sRemotePausePos, sRemotePauseAt, sRemoteStartPos, sRemoteStartAt;
static double sRemoteLastYTPos = -1, sRemoteLastYTAt;

BOOL YTMUSingServerStemActive(void) { return sRemote != nil; }

// Play/pause while a server stem owns playback: the original is paused by
// us, so a transport press must drive the stem. Without this the merged
// play button just re-plays the original, the tick re-pauses it, and the
// stem can never be paused.
BOOL YTMUSingServerTogglePause(BOOL wantPause) {
    if (!sRemote) return NO;
    if (wantPause == sRemoteUserPaused) return YES;
    sRemoteUserPaused = wantPause;
    double pos = CMTimeGetSeconds(sRemote.currentTime);
    if (wantPause) {
        [sRemote pause];
        YTMUDebugDeviceNoteLog(@"sing", [NSString stringWithFormat:@"Server stem paused by user time=%.2f", pos]);
    } else {
        sRemoteStartPos = MAX(0., isfinite(pos) ? pos : sRemoteStartPos);
        sRemoteStartAt = CACurrentMediaTime();
        [sRemote play];
        YTMUDebugDeviceNoteLog(@"sing", [NSString stringWithFormat:@"Server stem resumed by user time=%.2f", sRemoteStartPos]);
    }
    return YES;
}

static void YTMURemoteStop(BOOL resume) {
    BOOL sameTrack = [sRemoteVid isEqualToString:g_currentVideoID];
    double stemPos = sRemote ? CMTimeGetSeconds(sRemote.currentTime) : NAN;
    BOOL wasUserPaused = sRemoteUserPaused;
    if (sRemote) [sRemote pause];
    sRemote = nil;
    sRemoteVid = nil;
    sRemoteURL = nil;
    sRemoteMode = -1;
    sRemoteUserPaused = NO;
    if (resume && sameTrack && sRemotePausedByUs) {
        // Hand the original back at the position the stem reached, not
        // the stale spot where we paused it minutes ago.
        if (isfinite(stemPos) && stemPos > 0 && fabs(stemPos - sRemotePausePos) > 0.5)
            [[NSNotificationCenter defaultCenter] postNotificationName:@"YTMUSeekToTime" object:@(stemPos)];
        if (!wasUserPaused && [g_activePlayer respondsToSelector:@selector(play)])
            [g_activePlayer play];
    }
    sRemotePausedByUs = NO;
}

static void YTMURemoteStatus(NSString *state, double position, double drift) {
    if ([sRemoteStatus isEqualToString:state]) return;
    sRemoteStatus = state;
    YTMUDebugDeviceNoteLog(@"sing", [NSString stringWithFormat:@"%@ mode=%ld time=%.2f drift=%.3f server=1", state, (long)sRemoteMode, position, drift]);
}

static BOOL YTMUSingServerTick(void) {
    YTMUVocalSeparationManager *mgr = [YTMUVocalSeparationManager sharedInstance];
    NSInteger mode = sTestVid ? sTestMode : mgr.selectedMode;
    NSString *vid = g_currentVideoID;
    NSString *urlString = nil;
    if (YTMUSingServerModeEnabled()
        && mode != YTMUVocalSeparationModeNormal && vid.length == 11)
        urlString = YTMUSingServerStemURL(vid, mode);
    if (!urlString) {
        if (sRemote || sRemotePausedByUs) {
            YTMURemoteStop(YES);
            YTMURemoteStatus(@"Original restored (server)", YTMUSingVideoTime(), 0);
        }
        return NO;
    }
    sMode = mode;
    if (sRemote && ![sRemoteVid isEqualToString:vid]) YTMURemoteStop(YES);
    // Mode switch on the shared bar: swap the item in place at the STEM's
    // current position (the original's clock is frozen where we paused
    // it; using it would jump back minutes). replaceCurrentItem keeps
    // the player alive, so vocals <-> instrumental is a continuous slide.
    if (sRemote && sRemoteMode != mode && ![sRemoteURL isEqualToString:urlString]) {
        double pos = CMTimeGetSeconds(sRemote.currentTime);
        if (!isfinite(pos)) pos = YTMUSingVideoTime();
        AVPlayerItem *item = [AVPlayerItem playerItemWithURL:[NSURL URLWithString:urlString]];
        if (item) {
            [sRemote replaceCurrentItemWithPlayerItem:item];
            [sRemote seekToTime:CMTimeMakeWithSeconds(MAX(0., pos), NSEC_PER_SEC)];
            if (!sRemoteUserPaused) [sRemote play];
            sRemoteURL = [urlString copy];
            sRemoteMode = mode;
            sRemoteStartPos = MAX(0., pos);
            sRemoteStartAt = CACurrentMediaTime();
            YTMUDebugDeviceNoteLog(@"sing", [NSString stringWithFormat:@"Server stem switched in place mode=%ld time=%.2f", (long)mode, pos]);
        }
    }
    double now = CACurrentMediaTime();
    double yt = YTMUSingVideoTime();
    if (!isfinite(yt)) return YES;
    if (!sRemote) {
        BOOL advancing = sRemoteLastYTPos >= 0 && fabs(yt - sRemoteLastYTPos) > 0.05 && now - sRemoteLastYTAt < 1.0;
        sRemoteLastYTPos = yt;
        sRemoteLastYTAt = now;
        if (!sRemotePausedByUs) {
            if (!advancing) { YTMURemoteStatus(@"Waiting for playback (server)", yt, 0); return YES; }
            if (![g_activePlayer respondsToSelector:@selector(pause)]) return NO;
            [g_activePlayer pause];
            sRemotePausedByUs = YES;
            sRemotePausePos = yt;
            sRemotePauseAt = now;
            YTMURemoteStatus(@"Pausing original (server)", yt, 0);
            return YES;
        }
        if (fabs(yt - sRemotePausePos) > 0.5) { sRemotePausePos = yt; sRemotePauseAt = now; return YES; }
        if (now - sRemotePauseAt < 0.3) return YES;
        NSURL *url = [NSURL URLWithString:urlString];
        if (!url) return YES;
        sRemote = [AVPlayer playerWithURL:url];
        sRemoteVid = [vid copy];
        sRemoteURL = [urlString copy];
        sRemoteMode = mode;
        sRemoteUserPaused = NO;
        sRemoteStartPos = MAX(0., yt);
        sRemoteStartAt = now;
        sRemotePausePos = yt;
        [sRemote seekToTime:CMTimeMakeWithSeconds(MAX(0., yt), NSEC_PER_SEC)];
        [sRemote play];
        YTMURemoteStatus(@"Server stem playing; original paused", yt, 0);
        return YES;
    }
    double remotePos = CMTimeGetSeconds(sRemote.currentTime);
    double remoteDur = sRemote.currentItem ? CMTimeGetSeconds(sRemote.currentItem.duration) : NAN;
    // The lyrics/progress clock follows what is actually heard. The
    // original is paused, so without this the merged page freezes.
    if (isfinite(remotePos) && remotePos >= 0) g_currentPlaybackTime = remotePos;
    if (!sRemoteUserPaused && isfinite(remoteDur) && remoteDur > 0 && isfinite(remotePos) && remotePos >= remoteDur - 0.2) {
        YTMURemoteStop(YES);
        YTMURemoteStatus(@"Server stem ended; original resumed", yt, 0);
        return YES;
    }
    if (fabs(yt - sRemotePausePos) > 0.5) {
        // A seek on the (paused) original: move the stem there. Works
        // while user-paused too; the stem just stays paused at the target.
        [sRemote seekToTime:CMTimeMakeWithSeconds(MAX(0., yt), NSEC_PER_SEC)];
        sRemotePausePos = yt;
        sRemoteStartPos = MAX(0., yt);
        sRemoteStartAt = now;
        YTMURemoteStatus(@"Server stem realigned to seek", yt, 0);
    }
    NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
    if ([info[MPNowPlayingInfoPropertyPlaybackRate] doubleValue] > 0
        && [g_activePlayer respondsToSelector:@selector(pause)]) {
        // Play pressed on the original (native UI / lock screen): take it
        // as "resume the stem" and re-pause the original. Only realign if
        // the original actually moved (seek-then-play); its frozen pause
        // position must not drag the stem backwards.
        double p = YTMUSingVideoTime();
        [g_activePlayer pause];
        if (fabs(p - sRemotePausePos) > 0.5) {
            sRemotePausePos = p;
            [sRemote seekToTime:CMTimeMakeWithSeconds(MAX(0., p), NSEC_PER_SEC)];
            sRemoteStartPos = MAX(0., p);
        } else if (isfinite(remotePos)) {
            sRemoteStartPos = MAX(0., remotePos);
        }
        sRemoteStartAt = now;
        if (sRemoteUserPaused) {
            sRemoteUserPaused = NO;
            [sRemote play];
        }
        YTMURemoteStatus(@"Server stem realigned after play", sRemoteStartPos, 0);
    }
    if (sRemoteUserPaused) return YES;
    if (sRemote.currentItem.status == AVPlayerItemStatusReadyToPlay
        && sRemote.timeControlStatus != AVPlayerTimeControlStatusPlaying) [sRemote play];
    double expected = sRemoteStartPos + (now - sRemoteStartAt);
    double drift = remotePos - expected;
    if (isfinite(drift) && fabs(drift) > 0.35) {
        [sRemote seekToTime:CMTimeMakeWithSeconds(MAX(0., expected), NSEC_PER_SEC)];
        YTMURemoteStatus(@"Server stem realigned (drift)", expected, drift);
    }
    return YES;
}

static void YTMUSingNoteCandidates(AVPlayer *match, NSUInteger passing, double yt, double duration) {
    double now = CACurrentMediaTime();
    if (!sTestVid || now < sTestNextPlayerLog) return;
    sTestNextPlayerLog = now + 5.;
    NSArray<AVPlayer *> *players = sPlayers.allObjects;
    YTMUDebugDeviceNoteLog(@"sing-player-path", [NSString stringWithFormat:@"Match snapshot: controller=%@ yt=%.3f duration=%.3f cachedClock=%.3f candidates=%lu passing=%lu selected=%d",
        g_activePlayer ? NSStringFromClass([g_activePlayer class]) : @"none", yt, duration, g_currentPlaybackTime,
        (unsigned long)players.count, (unsigned long)passing, match != nil]);
    for (NSUInteger i = 0; i < MIN(players.count, 4u); i++) {
        AVPlayer *player = players[i];
        AVPlayerItem *item = player.currentItem;
        double pos = CMTimeGetSeconds(player.currentTime);
        double length = item ? CMTimeGetSeconds(item.duration) : NAN;
        YTMUDebugDeviceNoteLog(@"sing-player-path", [NSString stringWithFormat:@"Candidate %lu: %@ item=%@ status=%ld control=%ld rate=%.2f pos=%.3f delta=%.3f duration=%.3f muted=%d",
            (unsigned long)i, NSStringFromClass([player class]), item ? NSStringFromClass([item class]) : @"none", (long)item.status,
            (long)player.timeControlStatus, player.rate, pos, pos-yt, length, player.muted]);
    }
}

static void YTMUSingStatus(NSString *state, double position, double drift) {
    if ([sStatus isEqualToString:state]) return;
    sStatus = state;
    YTMUDebugDeviceNoteLog(@"sing", [NSString stringWithFormat:@"%@ mode=%ld time=%.2f drift=%.3f muted=%d", state, (long)sMode, position, drift, sOriginal.muted]);
}

static void YTMUReleaseStem(void) {
    [sStem stop];
    sStem = nil;
    sPlayingWindow = -1;
    if (sOriginal) sOriginal.muted = sPreviousMute;
    sOriginal = nil;
}

// Each window carries its absolute sample position. The tail is zero padded
// for the fixed-size model, but the player receives only the valid frames.
static NSData *YTMURenderWindow(NSString *path, NSInteger window, NSInteger mode, YTMUMDXSeparator *separator, NSError **err) {
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:path] commonFormat:AVAudioPCMFormatFloat32 interleaved:YES error:err];
    AVAudioFramePosition start = (AVAudioFramePosition)window * YTMUMDXWindowFrames;
    if (!file || start >= file.length || file.processingFormat.channelCount != 2 || file.processingFormat.sampleRate != YTMUMDXSampleRate) return nil;
    file.framePosition = start;
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:YTMUMDXWindowFrames];
    if (![file readIntoBuffer:buf error:err] || !buf.frameLength) return nil;
    NSUInteger n = buf.frameLength, size = YTMUMDXWindowFrames * sizeof(float);
    NSMutableData *samples = [NSMutableData dataWithLength:size * 6];
    float *in = samples.mutableBytes, *v = in + 2 * YTMUMDXWindowFrames, *b = v + 2 * YTMUMDXWindowFrames;
    memcpy(in, buf.audioBufferList->mBuffers[0].mData, n * 2 * sizeof(float));
    @synchronized (separator) {
        if (![separator separateInterleavedStereo:in frames:YTMUMDXWindowFrames vocalsLeft:v vocalsRight:v+YTMUMDXWindowFrames instrumentalLeft:b instrumentalRight:b+YTMUMDXWindowFrames error:err]) return nil;
    }
    float *stem = mode == YTMUVocalSeparationModeVocalOnly ? v : b;
    // Stereo PCM WAV; AVAudioPlayer retains this one in-memory window.
    uint32_t bytes = (uint32_t)n * 4, riff = bytes + 36;
    uint8_t header[44] = {'R','I','F','F',0,0,0,0,'W','A','V','E','f','m','t',' ',16,0,0,0,1,0,2,0,0x44,0xac,0,0,0x10,0xb1,2,0,4,0,16,0,'d','a','t','a',0,0,0,0};
    memcpy(header+4, &riff, 4); memcpy(header+40, &bytes, 4);
    NSMutableData *wav = [NSMutableData dataWithLength:44+bytes];
    memcpy(wav.mutableBytes, header, 44);
    int16_t *pcm = (int16_t *)((uint8_t *)wav.mutableBytes + 44);
    for (NSUInteger i=0; i<n; ++i) for (NSUInteger ch=0; ch<2; ++ch)
        pcm[2*i+ch] = (int16_t)lrintf(fmaxf(-1.f, fminf(1.f, stem[ch*YTMUMDXWindowFrames+i])) * 32767.f);
    return wav;
}

BOOL YTMUSingWriteInstrumental(NSURL *input, NSURL *output, YTMUMDXSeparator *separator, double expectedDuration, NSError **error) {
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:input error:error];
    AVAudioFramePosition frames = file.length;
    if (frames <= 0 || frames > (UINT32_MAX-36)/4 || (expectedDuration > 0 && fabs(frames/44100.-expectedDuration)>2.)) return NO;
    NSOutputStream *stream = [NSOutputStream outputStreamWithURL:output append:NO];
    [stream open];
    BOOL ok = YES;
    for (NSInteger w=0; ok && w*YTMUMDXWindowFrames<frames; ++w) @autoreleasepool {
        NSData *chunk = YTMURenderWindow(input.path,w,YTMUVocalSeparationModeBackgroundOnly,separator,error);
        NSUInteger count = MIN(frames-w*YTMUMDXWindowFrames,YTMUMDXWindowFrames)*4;
        if (chunk.length != count+44) { ok = NO; break; }
        NSMutableData *data = [chunk mutableCopy];
        uint32_t bytes = (uint32_t)(frames*4), riff = bytes+36;
        uint8_t *ptr = data.mutableBytes;
        memcpy(ptr+4,&riff,4); memcpy(ptr+40,&bytes,4);
        for (NSUInteger i=w ? 44 : 0; i<data.length;) {
            NSInteger wrote = [stream write:ptr+i maxLength:data.length-i];
            if (wrote<=0) { if (error) *error=stream.streamError; ok=NO; break; }
            i+=(NSUInteger)wrote;
        }
    }
    [stream close];
    return ok;
}

void YTMUSingDebugPlay(void) {
    if (!YTMUSingUnlocked()) return;
    YTMUVocalSeparationManager *mgr = YTMUVocalSeparationManager.sharedInstance;
    sTestVid = [YTMUResolveCurrentVideoID() copy] ?: g_currentVideoID;
    sTestMode = mgr.selectedMode == YTMUVocalSeparationModeNormal ? YTMUVocalSeparationModeBackgroundOnly : mgr.selectedMode;
    sTestDeadline = 0; sTestStartBy = CACurrentMediaTime()+120.; sTestNextPlayerLog = 0; sStatus = nil;
    YTMUDebugDeviceNoteLog(@"sing", [NSString stringWithFormat:@"Debug test vid=%@ mode=%ld time=%.3f", sTestVid ?: @"none", (long)sTestMode, YTMUSingVideoTime()]);
    YTMUSingStreamSetActive(YES);
    [mgr loadModelIfAvailableWithCompletion:^(BOOL ready, NSError *err){
        if (!ready) YTMUDebugDeviceNoteLog(@"sing", [NSString stringWithFormat:@"Model load failed: %@", err.localizedDescription]);
    }];
    YTMUSingPlaybackTick();
}

void YTMUSingPlaybackTick(void) {
    // Server mode first, even if a render tap attached earlier: the tap
    // stands down to passthrough in server mode (SingRenderTap.x), and
    // switching back to This iPhone must still stop/resume the stem.
    // Checking the tap first used to make server Sing unreachable
    // whenever the tap was live.
    YTMUSingRenderSetServerStandDown(YTMUSingServerModeEnabled());
    if (YTMUSingServerModeEnabled()) {
        if (sTestVid) sTestVid = nil;
        // A local second-player stem must not keep playing (with the
        // original muted) under the server stem.
        if (sStem || sOriginal) YTMUReleaseStem();
        YTMUSingServerTick();
        return;
    }
    // Render-chain Sing owns playback while its tap is live; the
    // second-player paths below would double the stem.
    if (YTMUSingRenderActive()) {
        // The tap can land after the fallback stem started (stem
        // picked mid-song): hand over cleanly, unmuting the original
        // the fallback muted, instead of stranding it muted.
        if (sStem || sOriginal) YTMUReleaseStem();
        // Still give a server stem its stop/resume on the way out.
        YTMUSingServerTick();
        return;
    }
    if (sTestVid && (!YTMUSingUnlocked() || !YTMUSingStreamIsActive() || ![sTestVid isEqualToString:g_currentVideoID] || CACurrentMediaTime()>=(sTestDeadline ?: sTestStartBy))) {
        YTMUDebugDeviceNoteLog(@"sing", sTestDeadline ? @"Debug test finished" : @"Debug test ended before stem start");
        sTestVid=nil;
    }
    if (YTMUSingServerTick()) return;
    if (!sTrack && !YTMUSingStreamIsActive()) return;
    YTMUVocalSeparationManager *mgr = [YTMUVocalSeparationManager sharedInstance];
    NSString *vid = g_currentVideoID;
    NSInteger mode = sTestVid ? sTestMode : mgr.selectedMode;
    NSString *path = (mgr.isSingEnabled || (sTestVid && mgr.isModelReady)) ? YTMUSingPreparedAudio(vid) : nil;
    if (!path || ![sTrack isEqualToString:path] || sMode != mode) {
        if (sTrack || path) {
            YTMUReleaseStem();
            sGeneration++; sRetryAfter = 0;
            sWindows = [NSMutableDictionary dictionary];
            sTrack = path; sMode = mode;
            YTMUSingStatus(path ? @"Input selected" : @"Original restored", g_currentPlaybackTime, 0);
        }
        if (!path) {
            sMode = mode;
            NSString *reason = !YTMUSingStreamIsActive() ? @"Preparation off" :
                mode == YTMUVocalSeparationModeNormal ? @"Preparation only; Normal mode" :
                !mgr.isModelReady ? @"Waiting for separation model" :
                !vid.length ? @"Waiting for video ID" : @"Waiting for stereo input for current track";
            YTMUSingStatus(reason, g_currentPlaybackTime, 0);
            return;
        }
    }
    double yt = YTMUSingVideoTime();
    double duration = [g_activePlayer respondsToSelector:@selector(currentVideoTotalMediaTime)] ? [g_activePlayer currentVideoTotalMediaTime] : 0.;
    AVPlayer *match = nil;
    NSUInteger passing = 0;
    for (AVPlayer *p in sPlayers) {
        if (!p.currentItem || p.currentItem.status != AVPlayerItemStatusReadyToPlay || p.timeControlStatus != AVPlayerTimeControlStatusPlaying || p.rate <= 0) continue;
        double pos = CMTimeGetSeconds(p.currentTime);
        double itemDuration = CMTimeGetSeconds(p.currentItem.duration);
        if (duration > 0 && isfinite(itemDuration) && fabs(itemDuration-duration)>2.) continue;
        if (!isfinite(pos) || !isfinite(yt) || fabs(pos-yt) > 0.65) continue;
        passing++;
        match = p;
    }
    if (passing != 1) match = nil;
    if (match != sOriginal || !match) YTMUReleaseStem();
    if (!match || (match.muted && match != sOriginal)) {
        YTMUSingStatus(passing > 1 ? @"Multiple matching AVPlayers" : match ? @"Matching AVPlayer already muted" : @"Waiting for matching playing AVPlayer", yt, 0);
        YTMUSingNoteCandidates(match, passing, yt, duration);
        return;
    }
    double t = MAX(0., CMTimeGetSeconds(match.currentTime));
    NSInteger index = (NSInteger)floor(t * YTMUMDXSampleRate / YTMUMDXWindowFrames);
    double offset = t - (double)index * YTMUMDXWindowFrames / YTMUMDXSampleRate;
    for (NSNumber *key in sWindows.allKeys) if (key.integerValue < index || key.integerValue > index+1) [sWindows removeObjectForKey:key];
    NSData *wav = sWindows[@(index)];
    NSInteger target = wav ? index+1 : index;
    if (!sWindows[@(target)] && !sRendering && CACurrentMediaTime() >= sRetryAfter) {
        sRendering = YES;
        NSUInteger generation = sGeneration;
        YTMUMDXSeparator *separator = mgr.separator;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
            NSError *err = nil;
            NSData *data = YTMURenderWindow(path,target,mode,separator,&err);
            dispatch_async(dispatch_get_main_queue(), ^{
                sRendering = NO;
                if (generation != sGeneration) return;
                if (data) sWindows[@(target)] = data;
                else {
                    sRetryAfter = CACurrentMediaTime()+3;
                    YTMUDebugDeviceNoteLog(@"sing", [NSString stringWithFormat:@"Window %ld unavailable code=%ld", (long)target, (long)err.code]);
                }
            });
        });
    }
    if (!wav) { YTMUReleaseStem(); YTMUSingStatus(@"Waiting for separated audio", t, 0); return; }
    if (index != sPlayingWindow || !sStem.isPlaying) {
        YTMUReleaseStem();
        NSError *err = nil;
        AVAudioPlayer *audio = [[AVAudioPlayer alloc] initWithData:wav error:&err];
        if (!audio || offset >= audio.duration) { YTMUSingStatus(@"Stem window unavailable", t, 0); return; }
        audio.enableRate = YES; audio.rate = match.rate; audio.volume = match.volume;
        audio.currentTime = offset;
        if (![audio play]) { YTMUSingStatus(@"Stem start failed", t, 0); return; }
        sOriginal = match; sPreviousMute = match.muted; match.muted = YES;
        if (!match.muted) {
            [audio stop]; YTMUReleaseStem();
            YTMUSingStatus(@"Original mute failed", t, 0); return;
        }
        sStem = audio; sPlayingWindow = index;
        if (sTestVid && !sTestDeadline) sTestDeadline=CACurrentMediaTime()+15.;
        YTMUSingStatus(@"Stem playing; original muted", t, audio.currentTime + t-offset - CMTimeGetSeconds(match.currentTime));
    } else {
        double drift = sStem.currentTime-offset;
        if (fabs(drift)>0.12) { sStem.currentTime = offset; YTMUSingStatus(@"Stem realigned", t, drift); }
        if (sStem.rate != match.rate) sStem.rate = match.rate;
        sStem.volume = match.volume;
    }
}

static NSString *YTMUClassName(id object) {
    return object ? NSStringFromClass([object class]) : @"(none)";
}

static void YTMURecordSingPlayer(AVPlayer *player, NSString *event) {
    if (!player || !event.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!sPlayers) sPlayers = [NSHashTable weakObjectsHashTable];
        [sPlayers addObject:player];
        YTMUVocalSeparationManager *manager = [YTMUVocalSeparationManager sharedInstance];
        if (!YTMUSingUnlocked() || manager.selectedMode == YTMUVocalSeparationModeNormal) return;

        AVPlayerItem *item = player.currentItem;
        if (!item) return;

        NSString *identity = [NSString stringWithFormat:@"%p:%p:%@", player, item, event];
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{ YTMUSingProbeEvents = [NSMutableSet set]; });
        @synchronized (YTMUSingProbeEvents) {
            if ([YTMUSingProbeEvents containsObject:identity]) return;
            [YTMUSingProbeEvents addObject:identity];
            if (YTMUSingProbeEvents.count > 96) [YTMUSingProbeEvents removeAllObjects];
        }

        AVAudioMix *mix = item.audioMix;
        NSUInteger inputCount = mix.inputParameters.count;
        NSDictionary *details = @{
            @"playerClass": YTMUClassName(player),
            @"itemClass": YTMUClassName(item),
            @"assetClass": YTMUClassName(item.asset),
            @"audioMixClass": YTMUClassName(mix),
            @"audioMixInputCount": @(inputCount),
            @"itemStatus": @(item.status),
        };
        NSString *message = [NSString stringWithFormat:
                            @"AVPlayer path event=%@ player=%@ item=%@ asset=%@ mix=%@ inputs=%lu status=%ld",
                            event, details[@"playerClass"], details[@"itemClass"],
                            details[@"assetClass"], details[@"audioMixClass"],
                            (unsigned long)inputCount, (long)item.status];
        NSData *payloadData = [NSJSONSerialization dataWithJSONObject:details options:0 error:nil];
        NSString *payloadText = payloadData ? [[NSString alloc] initWithData:payloadData encoding:NSUTF8StringEncoding] : @"{}";
        // The owner-debug uploader drops [YTMU...] lines to avoid recursively
        // uploading its own diagnostics, so keep this user-facing probe line
        // outside that reserved prefix while retaining the manual opt-in gate.
        NSString *debugLine = [NSString stringWithFormat:@"Sing player probe: %@ payload=%@", message, payloadText];
        NSLog(@"%@", debugLine);
        // The general /log uploader is intentionally Off by default. Route
        // this single, low-volume discovery event through the existing paired
        // owner-debug capture too; that channel still enforces its own opt-in,
        // pairing token, budget, and line cap before sending anything.
        YTMUDebugDeviceNoteLog(@"sing-player-path", debugLine);
        sendDebugLogWithPayload(@"sing-player-path", message, details);
    });
}

%hook AVPlayer
- (void)setRate:(float)rate {
    %orig;
    if (rate > 0) YTMURecordSingPlayer(self, @"rate");
}
- (void)playImmediatelyAtRate:(float)rate {
    %orig;
    YTMURecordSingPlayer(self, @"play-immediately");
}
- (void)replaceCurrentItemWithPlayerItem:(AVPlayerItem *)item {
    %orig;
    YTMURecordSingPlayer(self, @"replace-current-item");
}

- (void)play {
    %orig;
    YTMURecordSingPlayer(self, @"play");
}
%end
