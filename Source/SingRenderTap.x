// Sing, the Vitrine way, adapted to YouTube Music's player.
//
// Vitrine (Clone5030/vitrine, GPL-3.0) puts its engine between
// Spotify's mixer and its output: it pulls the mixer ahead of what
// plays (the lead), a worker separates 2 s windows in that lead, and
// each render plays the held mix with the vocals turned down. No
// second player, no download, no muting a matched AVPlayer.
//
// YTM has no mixer render callback to pull ahead from -- playback is
// an AVPlayer -- so the same architecture sits in an
// MTAudioProcessingTap on the player item instead. The tap cannot
// pull the decoder ahead, so the lead is a delay line: the mix is
// held in a ring, a worker separates MDX windows ahead of the read
// position, and the tap plays the held mix less the vocals at the
// selected level. Everything else follows Vitrine: dry while the
// lead fills or the model falls behind, flush on seek/track change,
// the lead taken off the reported clock so lyrics match what is
// heard, and no allocation or locking on the render thread. The tap
// attaches only while a stem is selected and processing is This
// iPhone, so Normal listening and Server mode never pay the delay
// line; a stem picked mid-song attaches on demand
// (YTMUSingRenderAttachCurrent) instead of waiting for the next
// play / track change.
//
// The MDX window is 5.92 s (vs Vitrine's 2 s model), so the lead is
// longer: windows hop a quarter window and overlap-add, and the read
// position trails the write position by window-hop plus inference
// margin. Outside a locally-processed stem the player item is
// never touched.
#import <AVFoundation/AVFoundation.h>
#import <MediaToolbox/MediaToolbox.h>
#import <stdatomic.h>
#import "LyricsShared.h"
#import "VocalSeparation.h"

#define YTMU_SING_RING_SECONDS 20
#define YTMU_SING_LEAD_SECONDS 5.5

static float *sMixRing;       // interleaved stereo
static float *sVocalRing;     // overlap-added vocals, interleaved
static float *sWeightRing;    // overlap-add weights, mono
static NSUInteger sRingFrames;
static atomic_ullong sWritePos;    // frames written (render thread)
static atomic_ullong sReadPos;     // frames played (render thread)
static atomic_ullong sSeparatedUpTo; // frames with vocals ready (worker)
static atomic_bool sTapLive;
static atomic_bool sServerStandDown; // server Sing owns playback: no delay line, no MDX
static atomic_bool sFlushed;
static double sRate = 44100;
static NSUInteger sChannels = 2;
static atomic_int sVocalGainMilli = 1000;  // 0..1000
static atomic_int sInstGainMilli = 1000;
static NSThread *sWorker;
static unsigned long long sNextWindow; // worker only
static double sExpectedTime = -1;      // render thread only

static NSUInteger YTMUSingWindowFrames(void) {
    return (NSUInteger)llround((double)YTMUMDXWindowFrames * sRate / YTMUMDXSampleRate);
}
static NSUInteger YTMUSingHopFrames(void) { return YTMUSingWindowFrames() / 4; }
static unsigned long long YTMUSingLeadFrames(void) {
    return (unsigned long long)llround(YTMU_SING_LEAD_SECONDS * sRate);
}

static void YTMUSingFlush(void);
BOOL YTMUSingRenderActive(void) { return atomic_load(&sTapLive) && !atomic_load(&sServerStandDown); }
void YTMUSingRenderSetServerStandDown(BOOL standDown) {
    BOOL was = atomic_exchange(&sServerStandDown, standDown);
    if (was != standDown) {
        // Drop the held lead either way: entering server mode must not
        // keep delaying the original, leaving it must not replay a
        // stale lead from before the switch.
        atomic_store(&sWritePos, 0);
        atomic_store(&sReadPos, 0);
        atomic_store(&sSeparatedUpTo, 0);
        YTMUSingFlush();
        YTMUDebugDeviceNoteLog(@"sing", standDown
            ? @"Render tap standing down (server mode)"
            : @"Render tap resuming (local mode)");
    }
}
double YTMUSingRenderLeadSeconds(void) {
    if (!atomic_load(&sTapLive) || atomic_load(&sServerStandDown)) return 0;
    unsigned long long w = atomic_load(&sWritePos);
    unsigned long long r = atomic_load(&sReadPos);
    if (w <= r) return 0;
    return MIN(YTMU_SING_LEAD_SECONDS, (double)(w - r) / sRate);
}

// Mode -> gains, Vitrine's level semantics: Normal is the mix as sung,
// Instrumental is mix less vocals, Vocals is the vocals alone.
void YTMUSingRenderSetMode(NSInteger mode) {
    int vocal = mode == YTMUVocalSeparationModeBackgroundOnly ? 0 : 1000;
    int inst = mode == YTMUVocalSeparationModeVocalOnly ? 0 : 1000;
    atomic_store(&sVocalGainMilli, vocal);
    atomic_store(&sInstGainMilli, inst);
}

static void YTMUSingFlush(void) {
    atomic_store(&sFlushed, true);
}

static void YTMUSingWorkerMain(void) {
    @autoreleasepool {
        float *window = malloc(YTMUMDXWindowFrames * 2 * sizeof(float));
        float *vL = malloc(YTMUMDXWindowFrames * sizeof(float));
        float *vR = malloc(YTMUMDXWindowFrames * sizeof(float));
        float *iL = malloc(YTMUMDXWindowFrames * sizeof(float));
        float *iR = malloc(YTMUMDXWindowFrames * sizeof(float));
        while (YES) {
            @autoreleasepool {
                if (!atomic_load(&sTapLive) || atomic_load(&sServerStandDown)) { [NSThread sleepForTimeInterval:0.2]; continue; }
                YTMUVocalSeparationManager *mgr = [YTMUVocalSeparationManager sharedInstance];
                unsigned long long write = atomic_load(&sWritePos);
                unsigned long long read = atomic_load(&sReadPos);
                if (atomic_exchange(&sFlushed, false)) {
                    sNextWindow = read;
                    atomic_store(&sSeparatedUpTo, read);
                }
                // Windows entirely behind the read position are useless.
                if (sNextWindow + YTMUSingWindowFrames() < read)
                    sNextWindow = read;
                // Normal mode on an already-tapped item: dry delay
                // line only, no MDX work until a stem is picked again.
                if (atomic_load(&sVocalGainMilli) >= 1000 &&
                    atomic_load(&sInstGainMilli) >= 1000) {
                    [NSThread sleepForTimeInterval:0.2];
                    continue;
                }
                if (!mgr.isModelReady || !mgr.separator ||
                    write < sNextWindow + YTMUSingWindowFrames()) {
                    [NSThread sleepForTimeInterval:0.05];
                    continue;
                }
                // Copy the window out of the ring, resampling to the
                // model's 44.1 kHz when the tap runs at 48 kHz.
                NSUInteger winFrames = YTMUSingWindowFrames();
                for (NSUInteger i = 0; i < YTMUMDXWindowFrames; i++) {
                    double src = (double)i * winFrames / YTMUMDXWindowFrames;
                    NSUInteger a = (NSUInteger)src;
                    double frac = src - a;
                    NSUInteger ia = (sNextWindow + a) % sRingFrames;
                    NSUInteger ib = (sNextWindow + MIN(a + 1, winFrames - 1)) % sRingFrames;
                    for (int ch = 0; ch < 2; ch++) {
                        float va = sMixRing[ia * 2 + ch];
                        float vb = sMixRing[ib * 2 + ch];
                        window[i * 2 + ch] = va + (vb - va) * (float)frac;
                    }
                }
                NSError *err = nil;
                BOOL ok = NO;
                @synchronized (mgr.separator) {
                    ok = [mgr.separator separateInterleavedStereo:window
                                                           frames:YTMUMDXWindowFrames
                                                       vocalsLeft:vL vocalsRight:vR
                                                 instrumentalLeft:iL instrumentalRight:iR
                                                            error:&err];
                }
                if (!ok) {
                    YTMUDebugDeviceNoteLog(@"sing", [NSString stringWithFormat:
                        @"Render window failed code=%ld", (long)err.code]);
                    [NSThread sleepForTimeInterval:1.0];
                    continue;
                }
                // Overlap-add the vocals back into the ring at the
                // window's position, Hann-weighted; the render side
                // divides by the accumulated weight.
                for (NSUInteger i = 0; i < winFrames; i++) {
                    double src = (double)i * YTMUMDXWindowFrames / winFrames;
                    NSUInteger a = MIN((NSUInteger)src, (NSUInteger)YTMUMDXWindowFrames - 1);
                    double phase = (double)i / winFrames;
                    float w = (float)(0.5 - 0.5 * cos(2 * M_PI * phase));
                    NSUInteger idx = (sNextWindow + i) % sRingFrames;
                    sVocalRing[idx * 2] += vL[a] * w;
                    sVocalRing[idx * 2 + 1] += vR[a] * w;
                    sWeightRing[idx] += w;
                }
                sNextWindow += YTMUSingHopFrames();
                atomic_store(&sSeparatedUpTo, sNextWindow);
            }
        }
    }
}

static void YTMUSingTapPrepare(MTAudioProcessingTapRef tap, CMItemCount maxFrames,
                               const AudioStreamBasicDescription *format) {
    sRate = format->mSampleRate > 0 ? format->mSampleRate : 44100;
    sChannels = format->mChannelsPerFrame;
    if (!sMixRing) {
        sRingFrames = (NSUInteger)(YTMU_SING_RING_SECONDS * 48000);
        sMixRing = calloc(sRingFrames * 2, sizeof(float));
        sVocalRing = calloc(sRingFrames * 2, sizeof(float));
        sWeightRing = calloc(sRingFrames, sizeof(float));
    }
    atomic_store(&sWritePos, 0);
    atomic_store(&sReadPos, 0);
    atomic_store(&sSeparatedUpTo, 0);
    sExpectedTime = -1;
    atomic_store(&sTapLive, true);
    YTMUSingFlush();
    if (!sWorker) {
        sWorker = [[NSThread alloc] initWithBlock:^{ YTMUSingWorkerMain(); }];
        sWorker.name = @"YTMUSingRenderWorker";
        sWorker.qualityOfService = NSQualityOfServiceUserInitiated;
        [sWorker start];
    }
    YTMUDebugDeviceNoteLog(@"sing", [NSString stringWithFormat:
        @"Render tap prepared rate=%.0f channels=%lu", sRate, (unsigned long)sChannels]);
}

static void YTMUSingTapUnprepare(MTAudioProcessingTapRef tap) {
    atomic_store(&sTapLive, false);
    YTMUDebugDeviceNoteLog(@"sing", @"Render tap unprepared");
}

static void YTMUSingTapProcess(MTAudioProcessingTapRef tap, CMItemCount numberFrames,
                               MTAudioProcessingTapFlags flags,
                               AudioBufferList *bufferListInOut,
                               CMItemCount *numberFramesOut,
                               MTAudioProcessingTapFlags *flagsOut) {
    CMTimeRange timeRange = kCMTimeRangeInvalid;
    OSStatus status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut,
                                                         flagsOut, &timeRange, numberFramesOut);
    if (status != noErr || !sMixRing || sChannels < 1 || sChannels > 2) return;
    // Server mode: dry passthrough, no delay line. The server stem
    // player owns the sound; holding the mix here would delay the
    // original and run MDX on a phone that chose Server to avoid it.
    if (atomic_load(&sServerStandDown)) { sExpectedTime = -1; return; }
    // Seek / track change: the source clock jumps, the held lead is
    // from before it and goes (Vitrine flushes on seek for the same
    // reason). The lead then refills dry-then-separated as at start.
    double start = CMTimeGetSeconds(timeRange.start);
    if (isfinite(start)) {
        if (sExpectedTime >= 0 && fabs(start - sExpectedTime) > 1.0) {
            atomic_store(&sWritePos, 0);
            atomic_store(&sReadPos, 0);
            atomic_store(&sSeparatedUpTo, 0);
            memset(sVocalRing, 0, sRingFrames * 2 * sizeof(float));
            memset(sWeightRing, 0, sRingFrames * sizeof(float));
            YTMUSingFlush();
        }
        sExpectedTime = start + (double)numberFrames / sRate;
    }
    // Only float32 buffers are rewritten; anything else plays dry.
    for (UInt32 b = 0; b < bufferListInOut->mNumberBuffers; b++) {
        if (bufferListInOut->mBuffers[b].mDataByteSize <
            numberFrames * sizeof(float) * (bufferListInOut->mBuffers[b].mNumberChannels ?: 1))
            return;
    }
    unsigned long long write = atomic_load(&sWritePos);
    unsigned long long read = atomic_load(&sReadPos);
    unsigned long long separated = atomic_load(&sSeparatedUpTo);
    unsigned long long lead = YTMUSingLeadFrames();
    float vocalGain = atomic_load(&sVocalGainMilli) / 1000.0f;
    float instGain = atomic_load(&sInstGainMilli) / 1000.0f;
    BOOL stem = vocalGain < 0.999f || instGain < 0.999f;
    for (CMItemCount i = 0; i < numberFrames; i++) {
        float inL, inR;
        if (bufferListInOut->mNumberBuffers >= 2) {
            inL = ((float *)bufferListInOut->mBuffers[0].mData)[i];
            inR = ((float *)bufferListInOut->mBuffers[1].mData)[i];
        } else if (sChannels == 2) {
            float *data = bufferListInOut->mBuffers[0].mData;
            inL = data[i * 2]; inR = data[i * 2 + 1];
        } else {
            inL = inR = ((float *)bufferListInOut->mBuffers[0].mData)[i];
        }
        NSUInteger wIdx = (write + i) % sRingFrames;
        sMixRing[wIdx * 2] = inL;
        sMixRing[wIdx * 2 + 1] = inR;
        float outL = 0, outR = 0;
        unsigned long long pos = read + i;
        if (write + i >= lead) {
            NSUInteger rIdx = pos % sRingFrames;
            float mixL = sMixRing[rIdx * 2];
            float mixR = sMixRing[rIdx * 2 + 1];
            if (stem && pos < separated && sWeightRing[rIdx] > 0.01f) {
                float vocL = sVocalRing[rIdx * 2] / sWeightRing[rIdx];
                float vocR = sVocalRing[rIdx * 2 + 1] / sWeightRing[rIdx];
                outL = (mixL - vocL) * instGain + vocL * vocalGain;
                outR = (mixR - vocR) * instGain + vocR * vocalGain;
            } else {
                outL = mixL; outR = mixR;  // dry while the lead fills
            }
            // The slot is consumed; clear it for its next lap.
            sVocalRing[rIdx * 2] = sVocalRing[rIdx * 2 + 1] = 0;
            sWeightRing[rIdx] = 0;
        }
        if (bufferListInOut->mNumberBuffers >= 2) {
            ((float *)bufferListInOut->mBuffers[0].mData)[i] = outL;
            ((float *)bufferListInOut->mBuffers[1].mData)[i] = outR;
        } else if (sChannels == 2) {
            float *data = bufferListInOut->mBuffers[0].mData;
            data[i * 2] = outL; data[i * 2 + 1] = outR;
        } else {
            ((float *)bufferListInOut->mBuffers[0].mData)[i] = (outL + outR) * 0.5f;
        }
    }
    atomic_store(&sWritePos, write + numberFrames);
    if (write + numberFrames >= lead)
        atomic_store(&sReadPos, read + numberFrames);
    else
        atomic_store(&sReadPos, 0);
}

static MTAudioProcessingTapRef YTMUSingCreateTap(void) {
    MTAudioProcessingTapCallbacks callbacks = {
        .version = kMTAudioProcessingTapCallbacksVersion_0,
        .clientInfo = NULL,
        .init = NULL,
        .finalize = NULL,
        .prepare = YTMUSingTapPrepare,
        .unprepare = YTMUSingTapUnprepare,
        .process = YTMUSingTapProcess,
    };
    MTAudioProcessingTapRef tap = NULL;
    OSStatus status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                                 kMTAudioProcessingTapCreationFlag_PostEffects, &tap);
    if (status != noErr) {
        YTMUDebugDeviceNoteLog(@"sing", [NSString stringWithFormat:
            @"Render tap create failed status=%d", (int)status]);
        return NULL;
    }
    return tap;
}

static char kYTMUSingTapAttachedKey;
// Last app playback item seen, remembered even in Normal / Server
// mode so switching to a locally-processed stem mid-song can attach
// without waiting for a play / track-change event. Only our own
// asset class is recorded, so the server-stem player (signed stem
// URL or cached file) never overwrites it.
static __weak AVPlayerItem *sLastAppItem;
static BOOL YTMUSingAssetIsOurs(AVAsset *asset) {
    if (!asset) return NO;
    if ([asset isKindOfClass:AVURLAsset.class]) {
        NSString *host = ((AVURLAsset *)asset).URL.host ?: @"";
        return [host containsString:@"googlevideo"] || [host containsString:@"youtube"];
    }
    NSString *assetClass = NSStringFromClass(asset.class);
    return [assetClass containsString:@"HAM"] || [assetClass containsString:@"YT"];
}
static BOOL YTMUSingAttachTap(AVPlayerItem *item) {
    if (!item) return NO;
    if (YTMUSingAssetIsOurs(item.asset)) sLastAppItem = item;
    // Local stem only: Normal listening and Server mode keep the
    // original item (and its clock) untouched. No model on disk
    // either: a dry delay line would only add silence/latency, and
    // the badge already says 需模型. Model-load completion retries
    // the attach once the separator is ready.
    YTMUVocalSeparationManager *mgr = [YTMUVocalSeparationManager sharedInstance];
    if (YTMUSingServerModeEnabled() ||
        mgr.selectedMode == YTMUVocalSeparationModeNormal ||
        !(mgr.isModelReady || mgr.isModelLoading || mgr.hasModelOnDisk))
        return NO;
    if (objc_getAssociatedObject(item, &kYTMUSingTapAttachedKey)) return YES;
    // Only the app's own playback item: our server-stem player and any
    // other AVPlayer in the process keep their audio untouched.
    AVAsset *asset = item.asset;
    if (!YTMUSingAssetIsOurs(asset)) {
        YTMUDebugDeviceNoteLog(@"sing", [NSString stringWithFormat:
            @"Render tap skipped asset=%@", NSStringFromClass(asset.class)]);
        return NO;
    }
    objc_setAssociatedObject(item, &kYTMUSingTapAttachedKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [asset loadValuesAsynchronouslyForKeys:@[@"tracks"] completionHandler:^{
        NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
        if (!tracks.count) {
            // Let a later play / attach-current retry instead of
            // remembering a tap that never landed.
            objc_setAssociatedObject(item, &kYTMUSingTapAttachedKey, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
        MTAudioProcessingTapRef tap = YTMUSingCreateTap();
        if (!tap) {
            objc_setAssociatedObject(item, &kYTMUSingTapAttachedKey, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
        AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
        NSMutableArray *params = [NSMutableArray array];
        for (AVAssetTrack *track in tracks) {
            AVMutableAudioMixInputParameters *p =
                [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
            p.audioTapProcessor = tap;
            [params addObject:p];
        }
        mix.inputParameters = params;
        dispatch_async(dispatch_get_main_queue(), ^{
            item.audioMix = mix;
            YTMUDebugDeviceNoteLog(@"sing", @"Render tap attached to player item");
        });
        CFRelease(tap);
    }];
    return YES;
}

BOOL YTMUSingRenderAttachCurrent(void) {
    if (YTMUSingRenderActive()) return YES;
    return YTMUSingAttachTap(sLastAppItem);
}

%hook AVPlayer
- (void)replaceCurrentItemWithPlayerItem:(AVPlayerItem *)item {
    %orig;
    YTMUSingAttachTap(item);
}
- (void)play {
    %orig;
    YTMUSingAttachTap(self.currentItem);
}
%end
