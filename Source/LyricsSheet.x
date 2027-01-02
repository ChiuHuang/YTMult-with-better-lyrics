#import "LyricsShared.h"
// LOC() for the duet marker strings. It resolves against the tweak's own bundle
// (Source/Utils/NSBundle+YTMU.m), NOT the main bundle -- plain NSLocalizedString
// would miss every key here and return the key name itself.
#import "Headers/Localization.h"
#import "YTMUVisualStyle.h"
#import "YTMULiquidGlassPreferences.h"
#import "Utils/YTMUS2TConversion.h"
#import <MediaPlayer/MediaPlayer.h>
#import "VocalSeparation.h"

// Provider candidates cache, keyed by video ID, PROCESS-lifetime, not
// per-VC: the old per-instance property died with the lyrics window, so
// closing and reopening the sheet for the same song re-probed every
// provider on the first tap of the providers button. Entries are tiny
// (names, line counts, scores, arrival times -- no lyrics), and a song
// change still drops its own entry in the refresh path below.
static NSMutableDictionary *g_ytmuProviderMenuCache = nil;

static NSDictionary *YTMUProviderMenuHit(NSString *vid) __attribute__((unused));
static NSDictionary *YTMUProviderMenuHit(NSString *vid) {
    if (vid.length == 0 || !g_ytmuProviderMenuCache) return nil;
    NSDictionary *hit = g_ytmuProviderMenuCache[vid];
    return ([hit isKindOfClass:[NSDictionary class]]) ? hit : nil;
}

// Arrival-delay mark for a same-lines tie: "+Xs" relative to the FASTEST
// candidate with the same line count, shown only when the group really has
// two or more members and both arrivals are known (elapsed_ms > 0 -- absent
// on pre-timing snapshots). Within 50ms of the fastest counts as a tie too:
// the probe's groups fire in parallel and 30ms is not information.
static NSString *YTMUProviderDelayText(NSArray *cands, NSInteger index) __attribute__((unused));
static NSString *YTMUProviderDelayText(NSArray *cands, NSInteger index) {
    if (![cands isKindOfClass:[NSArray class]] || index < 0 || index >= (NSInteger)cands.count) return @"";
    NSDictionary *me = cands[index];
    if (![me isKindOfClass:[NSDictionary class]]) return @"";
    NSInteger lines = [me[@"lines"] integerValue];
    double mine = [me[@"elapsed_ms"] doubleValue];
    if (mine <= 0 || lines <= 0) return @"";
    double base = -1;
    NSInteger group = 0;
    for (NSDictionary *c in cands) {
        if (![c isKindOfClass:[NSDictionary class]]) continue;
        if ([c[@"lines"] integerValue] != lines) continue;
        group++;
        double e = [c[@"elapsed_ms"] doubleValue];
        if (e > 0 && (base < 0 || e < base)) base = e;
    }
    if (group < 2 || base <= 0) return @"";
    double delta = (mine - base) / 1000.0;
    if (delta < 0.05) return @"";
    return [NSString stringWithFormat:@" · +%.1fs", delta];
}

static inline BOOL __attribute__((unused)) YTMUIsCJKChar(unichar c) {
    return ((c >= 0x3040 && c <= 0x309F) ||
            (c >= 0x30A0 && c <= 0x30FF) ||
            (c >= 0x31F0 && c <= 0x31FF) ||
            (c >= 0x3400 && c <= 0x4DBF) ||
            (c >= 0x4E00 && c <= 0x9FFF) ||
            (c >= 0xF900 && c <= 0xFAFF) ||
            (c >= 0x3000 && c <= 0x303F) ||
            (c >= 0xFF61 && c <= 0xFF9F) ||
            (c >= 0xFF00 && c <= 0xFFEF));
}

// Dynamic ink: white in dark mode, black in light mode. Deployment target is
// iOS 13 so colorWithDynamicProvider is always available at runtime.
// NOTE: lyrics chrome must use the YTMULyric* background-derived inks below,
// not these theme-based ones: the sheet sits on blurred artwork whose
// brightness is independent of the OS theme.
UIColor *YTMUAdaptiveInk(CGFloat darkAlpha, CGFloat lightAlpha) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        if (tc.userInterfaceStyle == UIUserInterfaceStyleLight)
            return [[UIColor blackColor] colorWithAlphaComponent:lightAlpha];
        return [[UIColor whiteColor] colorWithAlphaComponent:darkAlpha];
    }];
}
UIColor *YTMUAdaptiveFill(void) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        if (tc.userInterfaceStyle == UIUserInterfaceStyleLight)
            return [[UIColor blackColor] colorWithAlphaComponent:0.10];
        return [[UIColor whiteColor] colorWithAlphaComponent:0.15];
    }];
}
UIColor *YTMUAdaptiveShadow(void) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        if (tc.userInterfaceStyle == UIUserInterfaceStyleLight)
            return [[UIColor darkGrayColor] colorWithAlphaComponent:0.35];
        return [[UIColor blackColor] colorWithAlphaComponent:0.8];
    }];
}
BOOL YTMUInterfaceIsLight(UIView *v) {
    return v.traitCollection.userInterfaceStyle == UIUserInterfaceStyleLight;
}

// The lyric size range, and how many visual lines a row may occupy.
//
// The floor is well under the old 24pt on purpose. 24pt could not stop a long
// English line from wrapping to three, and since nothing was truncating, the
// floor was only delaying the wrap. Two lines, so a line and its translation sit
// on screen together without pushing the next line off the panel. Below the
// floor the text is too small to read, and the row wraps rather than shrinking
// further.
// The ceiling was raised from 28 to 34 at the user's ask ("text bigger"): the
// fit loop still decides per song, so a short-lined song simply sits at 34 and
// a long-lined one keeps the size the fit gives it.
static const CGFloat YTMULyricFontSizeMin = 20.0;
static const NSInteger YTMULyricMaxLinesPerRow = 2;

// In-line tightening: a wrapped line's rows were drawn at the font's full line
// height, which on boldSystemFont is generous. 0.95x pulls a two-line wrap
// together without letting descenders collide. It lives in the paragraph style
// so BOTH copies of the line (the dim base and the bright reveal) measure and
// wrap identically -- see YTMULyricTextAttributes below.
static const CGFloat YTMULineTighten = 0.95;

// How many visual lines `text` occupies in `width` at `font`. Real TextKit, a
// real font and a real width, because the number of lines is a property of the
// LAYOUT and not of the character count -- the old rule scaled from the count and
// so could not see it. round(), not ceil(): TextKit's line-fragment rect carries
// rounding on the last baseline, so a one-line string measures about 1.02 lines.
static NSInteger YTMUVisualLineCount(NSString *text, UIFont *font, CGFloat width) {
    if (text.length == 0 || width <= 0.0) return 1;
    CGRect r = [text boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX)
                                  options:NSStringDrawingUsesLineFragmentOrigin
                               attributes:@{NSFontAttributeName: font}
                                  context:nil];
    CGFloat lh = font.lineHeight;
    if (lh <= 0.0) return 1;
    return MAX((NSInteger)round(CGRectGetHeight(r) / lh), 1);
}

// Dynamic lyric type scale: one size per song from the longest line, so
// long lines fit without wrapping and rows never resize mid-song (no jump).
// Shadows stay absolute (never scaled) so they can't jump either.
static CGFloat s_lyricFontSize = 28.0;
static CGFloat YTMULyricMainFontSize(void) { return s_lyricFontSize; }
static CGFloat YTMULyricTransFontSize(void) { return s_lyricFontSize * 21.0 / 28.0; }
// The background cue (payload `bg`) and the romanization: an ANNOTATION under
// the line, not a line of its own.
//
// They were one point under the translation and BRIGHTER than it (ink 0.5 vs the
// translation's 0.35 on a dark backdrop), so a row carrying a cue read as three
// stacked lines. On Cubism that is worse than ugly: the TTML's x-bg is the vocal
// line again with the last morpheme swapped (the line is
// `ぎゅって抱いた空 って 泣いたから`, the cue `ぎゅって抱いた空 から`), so the
// reader was handed the same sentence twice at two sizes -- which is what the
// screenshots showed. better-lyrics*web does not draw the cue at all; this is
// the closest honest equivalent that keeps the data, and the ratio is a ratio so
// it follows the font-size setting instead of drifting at one size.
static CGFloat YTMULyricCueFontSize(void) { return s_lyricFontSize * 14.5 / 28.0; }

// One attribute set for BOTH copies of a lyric line: the dim resting copy
// (lyricLabel) and the bright reveal (wipeLabel). The wipe lights the line
// through a mask whose rectangles are measured with TextKit against THIS
// exact attribute set, so both copies must be laid out from it too. The two
// historical mismatches, both visible on the device:
//   * the reveal carried an NSKern the base copy did not, so the reveal
//     wrapped a word earlier than the dim copy under it and the mask lit
//     glyphs the base did not occupy;
//   * the labels honoured textAlignment only at draw time, while the
//     measuring layout manager laid every line out leading-aligned -- a
//     right-aligned duet row lit the mirror of the words it was singing.
// Kern is 0 on purpose: a nonzero kern must appear on BOTH copies or it is
// the first bug again.
static NSDictionary *YTMULyricTextAttributes(UIFont *font, NSTextAlignment align, UIColor *color) {
    NSMutableParagraphStyle *p = [[NSMutableParagraphStyle alloc] init];
    p.alignment = align;
    p.lineBreakMode = NSLineBreakByWordWrapping;
    p.lineSpacing = 0.0;
    p.lineHeightMultiple = YTMULineTighten;
    return @{NSFontAttributeName: font ?: [UIFont boldSystemFontOfSize:YTMULyricMainFontSize()],
             NSParagraphStyleAttributeName: p,
             NSForegroundColorAttributeName: color ?: UIColor.whiteColor,
             NSKernAttributeName: @0.0};
}

// Background-derived ink: the sheet sits on blurred artwork, which can be
// bright white while the OS is in dark mode (or dark while in light mode),
// so trait-based ink washes out. The artwork is sampled once per song (see
// ytmu_probeArtworkBrightness:); until sampled, fall back to the OS theme.
static int g_ytmu_bgLight = -1; // -1 unknown, 0 dark bg, 1 light bg

static BOOL YTMUBgIsLight(UIView *refView) {
    (void)refView;
    // Forced dark chrome (reference player look): white ink on a darkened
    // blurred field for every cover, bright or dark. The sampled bucket
    // still drives the artwork-tinted ink hue via s_ytmuArtworkMean.
    return NO;
}

// Mean artwork color for the current song, nil until the first cover lands.
// Sampled once per song in ytmu_probeArtworkBrightness: and read by every
// YTMULyricInk call (per cell configure, per chrome refresh), so it must
// never be resampled from inside the ink itself.
static UIColor *s_ytmuArtworkMean = nil;
static void YTMUSetArtworkMeanColor(UIColor *mean) {
    s_ytmuArtworkMean = mean;
}
static CGFloat YTMUColorLuma(CGFloat r, CGFloat g, CGFloat b) {
    return 0.299 * r + 0.587 * g + 0.114 * b;
}
// Luminance of the backdrop the ink sits on, from the brightness bucket: the
// light wash lands near white, the dark one near black.
static CGFloat YTMULyricBackdropLuma(UIView *refView) {
    return YTMUBgIsLight(refView) ? 0.90 : 0.08;
}
// Same alpha tuning as YTMUAdaptiveInk, keyed on background brightness
// instead of the OS theme, then pulled a little toward the artwork so the
// lyrics read as part of the cover instead of pasted pure black/white on it.
// A tinted ink that lands too close to the backdrop falls back to the plain
// one; with no cover sampled yet this returns the old color untouched.
static UIColor *YTMULyricInk(CGFloat darkAlpha, CGFloat lightAlpha, UIView *refView) {
    BOOL light = YTMUBgIsLight(refView);
    CGFloat alpha = light ? lightAlpha : darkAlpha;
    UIColor *plain = [(light ? [UIColor blackColor] : [UIColor whiteColor])
                      colorWithAlphaComponent:alpha];
    UIColor *mean = s_ytmuArtworkMean;
    if (!mean) return plain;
    CGFloat ar = 0, ag = 0, ab = 0;
    if (![mean getRed:&ar green:&ag blue:&ab alpha:NULL]) return plain;
    CGFloat r, g, b;
    if (light) {
        // Pure black is too flat on the light wash: take the artwork's own hue
        // at a darkness its luminance asks for (0.18..0.45), never at 0.
        CGFloat k = 0.18 + 0.27 * YTMUColorLuma(ar, ag, ab);
        r = ar * k; g = ag * k; b = ab * k;
    } else {
        // 14% toward the artwork hue: the text stays as light as the pure
        // white it replaces, so the contrast it had is preserved.
        const CGFloat k = 0.14;
        r = 1.0 - (1.0 - ar) * k;
        g = 1.0 - (1.0 - ag) * k;
        b = 1.0 - (1.0 - ab) * k;
    }
    if (fabs(YTMUColorLuma(r, g, b) - YTMULyricBackdropLuma(refView)) < 0.18) return plain;
    return [UIColor colorWithRed:r green:g blue:b alpha:alpha];
}
static UIColor *YTMULyricShadow(UIView *refView) {
    if (YTMUBgIsLight(refView))
        return [[UIColor darkGrayColor] colorWithAlphaComponent:0.35];
    return [[UIColor blackColor] colorWithAlphaComponent:0.8];
}
// Same idea as YTMULyricInk for pill/track fills.
static UIColor *YTMULyricFill(UIView *refView) {
    // Song-derived glass fill, never the sage/olive brand tokens: a green
    // pill on a red cover read as a foreign UI element (build 547 video).
    (void)refView;
    return YTMUSongGlassFill(0.42);
}
// Merged-page seek/volume geometry. The seek bar is the primary scrub
// affordance, so its track is 5pt with a 9pt knob; the volume slider is
// secondary and must read quieter than it (4pt track, 11pt thumb) -- the
// stock MPVolumeView pill thumb was the loudest thing in the bottom stack.
static const CGFloat kYTMUSeekTrackHeight = 5.0;
static const CGFloat kYTMUSeekKnobSize = 11.0;
static const CGFloat kYTMUVolumeThumbSize = 10.0;
static const CGFloat kYTMUVolumeTrackHeight = 4.0;
enum {
    kYTMUMergedVolumeLowIconTag = 7110,
    kYTMUMergedVolumeHighIconTag = 7111,
    kYTMUMergedSingBadgeTag = 7112,
};

// Song accent for small chrome (seek fill/knob, elapsed time, active Sing).
// YTMUSongAccent alone is tuned as the one loud spot (saturation to .92), so
// on a red cover the seek knob was a neon-red dot against grey times. Blend
// it toward the lyric ink: same hue family, no neon, and elapsed/knob/fill
// agree with each other instead of clashing. No sampled hue -> plain ink,
// never the sage/olive fallback the glass tokens carry.
static UIColor *YTMUChromeAccent(CGFloat inkBlend, UIView *refView) {
    CGFloat h = 0, sat = 0, b = 0;
    if (!YTMUSongHue(YTMULGArtworkTint(), &h, &sat, &b))
        return YTMULyricInk(0.95, 0.9, refView);
    // Calm song token, NOT YTMUSongAccent: that token is tuned vivid
    // (saturation to .92) as the one loud spot, so blending it 30% toward
    // ink still left seek fill/knob/elapsed and the taptic waveform
    // neon pink-red on a red cover (device video). Cap saturation in the
    // glass band and lift brightness, then blend: hue family survives,
    // the alarm colour does not.
    UIColor *calm = [UIColor colorWithHue:h
                               saturation:MIN(.40, MAX(.16, sat * .50))
                               brightness:MIN(.92, MAX(.74, b))
                                    alpha:1.0];
    return YTMULGBlendColor(calm, YTMULyricInk(1.0, 1.0, refView),
                            MAX(inkBlend, 0.45));
}

// Cached slider artwork for the merged volume row. MPVolumeView owns the
// slider and may rebuild it (route change, layout), so styling is re-applied
// from the merged layout pass; the images are cached by colour and only
// re-set when the slider does not already carry them, so a layout pass that
// changes nothing also invalidates nothing.
static UIImage *YTMUVolumeThumbImage(UIColor *fill) {
    static UIImage *image;
    static UIColor *imageColor;
    if (image && [imageColor isEqual:fill]) return image;
    CGFloat d = kYTMUVolumeThumbSize;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(d, d), NO, 0.0);
    [fill setFill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(0.5, 0.5, d - 1.0, d - 1.0)] fill];
    image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    imageColor = fill;
    return image;
}
static UIImage *YTMUVolumeTrackImage(UIColor *fill, int slot) {
    // One cache slot per side (0 = minimum, 1 = maximum): their colours
    // differ, so a single slot keyed on colour would regenerate both images
    // on every layout pass.
    static UIImage *images[2];
    static UIColor *colors[2];
    CGFloat h = kYTMUVolumeTrackHeight;
    if (images[slot] && [colors[slot] isEqual:fill]) return images[slot];
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(9.0, h), NO, 0.0);
    [fill setFill];
    [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, 9.0, h)
                                cornerRadius:h * 0.5] fill];
    UIImage *raw = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    UIImage *image = [raw resizableImageWithCapInsets:UIEdgeInsetsMake(0, 4, 0, 4)
                                          resizingMode:UIImageResizingModeStretch];
    images[slot] = image;
    colors[slot] = fill;
    return image;
}
static void YTMUStyleMergedVolumeSlider(UISlider *slider, UIView *refView) {
    if (!slider) return;
    UIColor *ink = YTMULyricInk(1.0, 1.0, refView);
    UIColor *minTint = [ink colorWithAlphaComponent:0.55];
    UIColor *maxTint = [ink colorWithAlphaComponent:0.22];
    UIColor *thumbTint = [ink colorWithAlphaComponent:0.95];
    if (![slider.minimumTrackTintColor isEqual:minTint])
        slider.minimumTrackTintColor = minTint;
    if (![slider.maximumTrackTintColor isEqual:maxTint])
        slider.maximumTrackTintColor = maxTint;
    if (![slider.thumbTintColor isEqual:thumbTint])
        slider.thumbTintColor = thumbTint;
    // Tint alone cannot shrink the stock pill thumb or thin the track; the
    // images can. If the system slider ever ignores them the tints above
    // still leave a functional, quieter control.
    UIImage *thumb = YTMUVolumeThumbImage(thumbTint);
    if (slider.currentThumbImage != thumb) {
        [slider setThumbImage:thumb forState:UIControlStateNormal];
        [slider setThumbImage:thumb forState:UIControlStateHighlighted];
    }
    UIImage *minTrack = YTMUVolumeTrackImage(minTint, 0);
    if (slider.currentMinimumTrackImage != minTrack)
        [slider setMinimumTrackImage:minTrack forState:UIControlStateNormal];
    UIImage *maxTrack = YTMUVolumeTrackImage(maxTint, 1);
    if (slider.currentMaximumTrackImage != maxTrack)
        [slider setMaximumTrackImage:maxTrack forState:UIControlStateNormal];
}

// Layout passes must not dirty-mark views whose geometry did not move:
// a same-value frame write can still re-enter layout on the host, and
// the merged page lays out under a 120Hz tick. Every merged-layout
// frame goes through here.
static void YTMUSetFrameIfChanged(UIView *view, CGRect frame) {
    if (view && !CGRectEqualToRect(view.frame, frame)) view.frame = frame;
}
static void YTMUSetHiddenIfChanged(UIView *view, BOOL hidden) {
    if (view && view.hidden != hidden) view.hidden = hidden;
}

// Base wash + blur style, also keyed on background brightness (not the OS
// theme). Snapshots: re-resolve via ytmu_refreshBgDerivedInk when the probe
// lands (until then YTMUBgIsLight falls back to the OS theme).
static UIColor *YTMUBgBaseColor(UIView *refView) {
    if (YTMUBgIsLight(refView)) return [UIColor systemBackgroundColor];
    return [[UIColor blackColor] colorWithAlphaComponent:0.95];
}
static UIBlurEffectStyle YTMUBgBlurStyle(UIView *refView) {
    return YTMUBgIsLight(refView) ? UIBlurEffectStyleLight : UIBlurEffectStyleDark;
}
// Scrim over the blur. Light enough to let the cover read through, dark
// enough for the white ink; keyed on the same brightness bucket as the wash
// above. Both copies (viewDidLoad + ytmu_refreshBgDerivedInk) read it, so the
// two can never drift apart.
static CGFloat YTMUBgOverlayAlpha(UIView *refView) {
    (void)refView;
    // 0.55 let the enlarged face's dark hair block survive as a near-black
    // slab on the right while the pale left stayed bright, so lyric
    // contrast changed mid-line (build 547 video). 0.68 evens the field;
    // the song hue still reads through the blur + tint under it.
    return 0.68;
}
static UIColor *YTMUBgOverlayColor(UIView *refView) {
    // The cover's own mean colour pulled most of the way to black, not an
    // olive blend: the wash darkens toward the song, not toward green.
    UIColor *mean = s_ytmuArtworkMean;
    UIColor *shade = mean ? YTMULGBlendColor([UIColor blackColor], mean, .30)
                          : [UIColor blackColor];
    return [shade colorWithAlphaComponent:YTMUBgOverlayAlpha(refView)];
}

// Device-side simplified->traditional display conversion, gated by the
// existing lyricsAutoZhConvert setting (default on) and a Traditional
// target. The server converts too when OpenCC is installed there; this
// pass covers the paths it misses (deployed server without OpenCC,
// LLM/Google output that came back in Simplified characters).
static BOOL YTMUAutoZhConvertEnabled(void) {
    NSString *lang = YTMUTargetLang();
    BOOL tradTarget = [lang isEqualToString:@"zh-TW"] || [lang containsString:@"Hant"];
    if (!tradTarget) return NO;
    return YTMULyricsPreference(@"lyricsAutoZhConvert", YES);
}
static BOOL YTMUTextHasKana(NSString *text) {
    if (!text.length) return NO;
    NSMutableCharacterSet *kana = [NSMutableCharacterSet characterSetWithRange:(NSRange){0x3040, 0x31FF}];
    [kana addCharactersInRange:(NSRange){0xFF66, 0xFF9F}];
    return [text rangeOfCharacterFromSet:kana].location != NSNotFound;
}
// Mean artwork color for the song-tinted background wash.
static UIColor *YTMUArtworkAverageColor(UIImage *img) {
    CGImageRef cg = img.CGImage;
    if (!cg) return nil;
    uint8_t px[8 * 8 * 4] = {0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return nil;
    CGContextRef ctx = CGBitmapContextCreate(px, 8, 8, 8, 8 * 4, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;
    CGContextDrawImage(ctx, CGRectMake(0, 0, 8, 8), cg);
    CGContextRelease(ctx);
    unsigned long r = 0, g = 0, b = 0;
    int n = 0;
    for (int i = 0; i < 64; i++) {
        if (px[i * 4 + 3] < 16) continue;
        r += px[i * 4]; g += px[i * 4 + 1]; b += px[i * 4 + 2]; n++;
    }
    if (!n) return nil;
    return [UIColor colorWithRed:r / (CGFloat)n / 255.0
                           green:g / (CGFloat)n / 255.0
                            blue:b / (CGFloat)n / 255.0 alpha:1.0];
}

// Mean luminance of a thumbnail; -1 when unsampleable.
static CGFloat YTMUArtworkLuminance(UIImage *img) {
    if (!img) return -1;
    CGImageRef cg = img.CGImage;
    if (!cg) return -1;
    // Fixed-size buffer: a const size_t extent would be a VLA, which cannot
    // take an initializer in C.
    uint8_t px[8 * 8 * 4] = {0};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return -1;
    CGContextRef ctx = CGBitmapContextCreate(px, 8, 8, 8, 8 * 4, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return -1;
    CGContextDrawImage(ctx, CGRectMake(0, 0, 8, 8), cg);
    CGContextRelease(ctx);
    double r = 0, g = 0, b = 0;
    for (size_t i = 0; i < 64; i++) {
        r += px[i * 4] / 255.0;
        g += px[i * 4 + 1] / 255.0;
        b += px[i * 4 + 2] / 255.0;
    }
    r /= 64.0; g /= 64.0; b /= 64.0;
    return (CGFloat)(0.299 * r + 0.587 * g + 0.114 * b);
}

// One timing for the whole "a line arrives" gesture: the table scroll and the
// activation pop run on the same curve and the same clock, so the line lands
// and lights up as one motion. It also bounds how long a scroll may be treated
// as in flight (see ytmu_scrollToRow:instant:).
static const NSTimeInterval YTMUTransitionDuration = 0.28;
// Restrained activation pop: the old 1.04 / alpha 0.3 / 0.5s read as a jump.
// A LINE-SYNCED row only. A word-synced row gets the highlight fade instead
// (ytmu_beginHighlightArrivalWithDuration), because a pop under a moving wipe
// fights the mask for 0.28s -- and it used to get a per-word sway on top of
// that, which is gone (see the wobble note below).
static const CGFloat YTMUPopScale = 1.018;
static const CGFloat YTMUPopStartAlpha = 0.6;

// The rest of this block is braccato parity (better-lyrics/braccato, cloned to
// the temp dir for reference). Its numbers are in packages/core/src/styles/
// variables.css and its timings in engine.ts; nothing is vendored.
static const NSTimeInterval YTMUHighlightFadeInDuration = 0.33;   // variables.css:90
static const NSTimeInterval YTMUHighlightFadeOutDuration = 0.50;  // variables.css:94
// braccato rests the sung line at 37% of the viewport, not the middle, so the
// lines still to come have somewhere to go. engine.ts:125.
static const CGFloat YTMUScrollTargetRatio = 0.37;
// THE HIGHLIGHT GLOW IS GONE, and this is why, because it cannot be done here.
//
// braccato has one: a drop-shadow that starts fat around the word being sung and
// shrinks over 1.2x that word's time (variables.css:105-108). On a CSS engine a
// shadow is drawn as a blurred copy of the glyphs and nothing clips it, so it
// reads as a halo. Here the reveal layer sits behind a CAShapeLayer MASK, and a
// mask has no falloff -- it is opaque or it is not. So the shadow can only ever
// appear as: mask widened around the word -> the blur fills that rectangle ->
// the mask cuts it at the rectangle's edge -> a box with crisp vertical sides
// that extends past the glyphs into empty space. That is exactly what the
// device screenshot showed, and it is not a tuning problem. Animating the radius
// (what ac9ca4e did) made it worse rather than better, because it also threw
// the rasterized bitmap away 24 times a word.
//
// Doing it properly needs a per-pixel mask -- a mask whose ALPHA falls off, not
// a binary path -- which is a different renderer, not a constant. Until that
// exists the honest answer is no glow. The reveal itself (a solid prefix with a
// gradient edge on the word being sung) is the feature, and it is unaffected.
// How often the wipe mask may be rewritten, in milliseconds. Below the 8.3ms of
// a 120Hz frame, so it never costs the wipe a visible step, and above zero so a
// paused player (or a cursor that has not moved) writes nothing at all.
//
// This replaced a 24-step quantization of each word's fraction. That number was
// protecting the mask from being rebuilt -- but the mask is re-rendered every
// frame regardless, because the feather inside it moves, so the only thing the
// quantization ever saved was the construction of a few rectangles. It cost
// smoothness and bought nothing: 24 steps across a 400ms word is a step every
// 17ms, which reads as a crawl rather than a wipe.
static const double YTMUMaskWriteFloorMs = 4.0;
// The continuous sweep (spoti.pw's SGRKaraokeWordView): the feather is a
// FIXED-width strip riding the cursor, not a ramp that restarts at every word,
// and the cursor is a monotone cubic through (word start, word leading edge)
// knots -- so the edge crosses word boundaries AND the spaces between them at
// its own constant softness instead of jumping back and racing forward each
// word. Its width scales with the fitted face the way spoti.pw's 22pt edge
// sits on its 30pt face; a fixed pt value would smear an 18pt fitted row.
static const CGFloat YTMUWipeFeatherFontShare = 0.38;
static const CGFloat YTMUWipeFeatherMinPt = 8.0;
// The word wobble is GONE, and this is the note so it does not come back.
//
// braccato's keyframes are translateX(0.05em) + scaleX(1.025) peaking at 12.5%
// and settling at 75%, over 1s, per word (variables.css:111-120). Only the
// translate half ever worked here: a scaleX about a full-width label's centre
// drags the glyphs toward the middle instead of squashing the word, which needs
// one layer per word. So what we shipped was half a decoration.
//
// The half that shipped cost the most expensive thing in the tick. A transform
// on a view makes the layer give up the bitmap it captured at its own bounds,
// so a 1.4pt sway was re-rasterizing two full-width CJK labels -- text plus
// shadow, at screen scale -- sixty or 120 times a second, for a whole second
// per word. Quantizing it to sixteen steps only made it sixteen instead of 120.
// On a CSS engine that transform is free on the compositor; here it is not free
// at all, and nothing about the line reads better for it. The wipe's own moving
// edge is the motion worth having.
// A line-synced row still gets an arrival (ytmu_beginHighlightArrivalWithDuration:
// a fade). It is the sway that was removed, not the arrival.
// The old karaoke overshoot (leading edge past the word, pulled back over its
// last fifth) is gone with the fractional sweep: word-level timing has no
// sub-word position to overshoot into. Only the word edges move now.
static const NSTimeInterval YTMUWaveOscillationDuration = 1.25;  // variables.css:139
// Distance ladder: opacity by how far a row sits from the sung line. braccato's
// Sustain theme pairs each step with a blur; the blur needs an effect view per
// row and reads as a notification card, so only the opacity moves.
// The old tail (0.52/0.28/0.0) made the not-yet-sung lines almost invisible on
// a bright or teal blurred artwork (audit L3) while the sung/next rows were
// fine. The floor now holds at .38 instead of collapsing to 0 -- distant lines
// stay readable, and the active row still pops because it is the only
// full-brightness ink.
static const CGFloat YTMUDistanceLadder[6] = { 1.0, 0.95, 0.90, 0.85, 0.80, 0.75 };
static const NSInteger YTMUDistanceLadderSteps = 5;
// A wipe is only honest when the parts actually tile the line. Payloads in
// the wild carry wordSynced rows whose parts are degenerate -- one part,
// every start identical, zero durations, or a span covering a sliver of
// the line -- and sweeping those parked the feather mid-line: half the
// line white, half grey, for seconds (build 547 video). Those rows get
// the clean full-line highlight instead. Conservative on purpose: real
// AMLL/Apple parts are monotonic, positive-duration and span the line.
static BOOL YTMUWordTimingReliable(NSDictionary *lyric) {
    NSArray *parts = lyric[@"parts"];
    if (![parts isKindOfClass:[NSArray class]] || parts.count < 2) return NO;
    double firstStart = -1, prevStart = -1, lastEnd = -1;
    NSInteger timed = 0;
    for (id raw in parts) {
        if (![raw isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *part = raw;
        NSString *words = [part[@"words"] isKindOfClass:[NSString class]] ? part[@"words"] : @"";
        if (![words stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]].length) continue;
        double start = [part[@"startTimeMs"] doubleValue];
        double dur = [part[@"durationMs"] doubleValue];
        if (start < prevStart) return NO;          // out of order: not a sweep
        if (firstStart < 0) firstStart = start;
        prevStart = start;
        if (dur > 0) { timed++; lastEnd = MAX(lastEnd, start + dur); }
    }
    if (timed < 2 || lastEnd <= firstStart) return NO;
    double lineDur = [lyric[@"durationMs"] doubleValue];
    if (lineDur > 0 && (lastEnd - firstStart) < lineDur * 0.35) return NO;
    return YES;
}
// Row of the animated scroll currently in flight, -1 when the table is at
// rest. A second target arriving inside the transition would queue behind the
// first and the two fight, so the caller jumps instead (see the method below).
static NSInteger s_scrollInFlightRow = -1;
static NSTimeInterval s_scrollStartedAt = 0;
static void YTMUResetScrollTracking(void) {
    s_scrollInFlightRow = -1;
    s_scrollStartedAt = 0;
}

// Provider tier icons (concept: better-lyrics lyricsDock syncTypeIcons —
// 3 top bars + full-width bottom bar, full-vs-dim count encodes richness,
// same sync colors). Redrawn from scratch with UIBezierPath; no upstream
// SVG data is copied in.
static UIColor *YTMUTierColor(NSString *tier) {
    if ([tier isEqualToString:@"wbw"])
        return [UIColor colorWithRed:0xAA / 255.0 green:0xD1 / 255.0 blue:0xFF / 255.0 alpha:1.0];
    if ([tier isEqualToString:@"line"])
        return [UIColor colorWithRed:0xC9 / 255.0 green:0xF8 / 255.0 blue:0xDA / 255.0 alpha:1.0];
    return [[UIColor whiteColor] colorWithAlphaComponent:0.7]; // plain / unknown
}

static UIImage *YTMUTierIcon(NSString *tier, CGFloat size) {
    if (size <= 0) size = 18;
    // Full bars in left->right order; the bottom bar always stays dim.
    // wbw = 2 (word), line = 3, plain/unknown = 0.
    NSInteger full = 0;
    if ([tier isEqualToString:@"wbw"]) full = 2;
    else if ([tier isEqualToString:@"line"]) full = 3;
    UIColor *base = YTMUTierColor(tier);
    CGFloat baseAlpha = CGColorGetAlpha(base.CGColor);
    CGFloat s = size / 1024.0;
    CGRect bars[4] = {
        CGRectMake(0, 239 * s, 277 * s, 233 * s),
        CGRectMake(337 * s, 240 * s, 219 * s, 233 * s),
        CGRectMake(636 * s, 239 * s, 390 * s, 233 * s),
        CGRectMake(0, 552 * s, 1024 * s, 233 * s),
    };
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(size, size), NO, 0);
    for (int i = 0; i < 4; i++) {
        BOOL isFull = (i < 3 && i < full);
        UIColor *c = isFull ? base : [base colorWithAlphaComponent:baseAlpha * 0.5];
        [c setFill];
        [[UIBezierPath bezierPathWithRoundedRect:bars[i] cornerRadius:48 * s] fill];
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

%hook YTMLightweightMusicDescriptionShelfCell

- (void)layoutSubviews {
    %orig;

    UILabel *descriptionLabel = [self valueForKey:@"_descriptionLabel"];
    if (descriptionLabel) {
        CGRect f = descriptionLabel.frame;
        if (f.origin.x < 18) {
            CGFloat diff = 18 - f.origin.x;
            f.origin.x = 18;
            f.size.width = MAX(0, f.size.width - diff);
            descriptionLabel.frame = f;
        }
    }

    if ([self respondsToSelector:@selector(lyrics)] && self.lyrics) {
        CGRect f = self.lyrics.frame;
        if (f.origin.x < 18) {
            CGFloat diff = 18 - f.origin.x;
            f.origin.x = 18;
            f.size.width = MAX(0, f.size.width - diff);
            self.lyrics.frame = f;
        }
        self.lyrics.textContainerInset = UIEdgeInsetsMake(0, 4, 0, 4);
    }
}

- (void)setRenderer:(id)renderer {
    %orig;

    sendDebugLog(@"[OK] 成功進入歌詞 Cell (YTMLightweightMusicDescriptionShelfCell)");

    UILabel *descriptionLabel = [self valueForKey:@"_descriptionLabel"];
    if (!descriptionLabel) {
        sendDebugLog(@"[WARN] 找不到 _descriptionLabel");
        return;
    }

    if (!g_lyricsCache) {
        g_lyricsCache = [[NSMutableDictionary alloc] init];
    }

    NSString *videoID = g_currentVideoID;
    if (!videoID) return;

    if (g_lyricsCache[videoID]) {
        NSString *translatedText = g_lyricsCache[videoID];
        descriptionLabel.text = translatedText;

        if ([self respondsToSelector:@selector(lyrics)] && self.lyrics) {
            self.lyrics.text = translatedText;
        }
        return;
    }

    sendDebugLog([NSString stringWithFormat:@"準備向伺服器要歌詞: %@", videoID]);

    NSString *serverURL = [NSString stringWithFormat:@"%@/api/lyrics?v=%@&lang=%@%@", YTMUApiBase(), videoID, YTMUUrlEncode(YTMUTargetLang()), YTMUAutoZhParam()];
    NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:serverURL]];

    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (!error && data) {
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (json && json[@"translated_lyrics"]) {
                NSString *newLyrics = json[@"translated_lyrics"];
                g_lyricsCache[videoID] = newLyrics;

                dispatch_async(dispatch_get_main_queue(), ^{
                    if ([g_currentVideoID isEqualToString:videoID]) {
                        descriptionLabel.text = newLyrics;

                        if ([self respondsToSelector:@selector(lyrics)] && self.lyrics) {
                            self.lyrics.text = newLyrics;
                        }
                        [self setNeedsLayout];
                    }
                });
            }
        }
    }] resume];
}

%end


// Lyric row gutters. Portrait and the fullscreen landscape layout share this
// one table, so the margins are cell constraints built once at init (never
// recomputed per row or per payload): they therefore hold through a song
// change, a raw -> final swap and a rotation with no jump. The landscape
// album column never leans on the CELL gutter: the landscape pass insets the
// table's own frame by kLyricsGap on both sides (the "cell adds its own
// gutter" comment there), so one leading value can serve both orientations.
// Was 56/34, which put the text column visibly off-center (157px left vs
// 105px right on a 3x device); now symmetric at the same SUM, so the fitted
// row width -- and therefore the per-song type size -- does not move.
static CGFloat YTMULyricGutterLeading(void) { return 45.0; }
static CGFloat YTMULyricGutterTrailing(void) { return 45.0; }

// Row vertical padding, held in one place so -ytmu_setRowCollapsed: can take it
// to zero. A hidden label still reports its intrinsic size through its
// constraints, so an "empty" row keeps a full lyric line's height unless the
// padding itself is collapsed.
// Tightened from 14/10/14 at the user's ask ("line distance smaller"): lines
// still separate visibly -- the translation needs its own band -- but a sheet
// of 50 lines no longer reads as airy as a playlist.
// Then 9 -> 12 at the audit's L11: with intra-group (lyric -> translation) at
// 7pt, an inter-group separation of 9pt was too close to it (117px vs 143px at
// 3x) and the reader could not tell which translation belonged to which
// original. This pad is the BETWEEN-GROUPS one; the intra-group gap below
// stays put because taking it down re-opens the "glued into one line" report
// this value was raised to fix.
static const CGFloat YTMURowPadTop = 14.0;
// Gap between a lyric line and its translation. 6pt read as a single glued
// string at 0.68x scale -- "Every single morning ((Huh)" followed by
// "（哈）每一個清晨" looked like one mangled line rather than two. The
// translation is already visually distinct (smaller, dimmer), it just needed
// room to be read as its own line.
static const CGFloat YTMURowPadGap = 6.0;
static const CGFloat YTMURowPadBottom = 10.0;
// Gap above a duet voice marker. Smaller than YTMURowPadTop on purpose: the
// marker belongs to the row it introduces, so it sits closer to the content
// edge and the lyric line below it keeps the same rhythm as every other line.
static const CGFloat YTMUSingerPadTop = 6.0;
// Gap between a lyric line and the background cue / romanization hanging off
// it. Tighter than YTMURowPadGap: the cue belongs to the line above it the way
// the voice marker does, while the translation is a separate thing and keeps
// the full gap.
static const CGFloat YTMUSubRowPadGap = 5.0;

// ---------------------------------------------------------------------------
// Duet display mode. Two answers to the same question, both asked for, so both
// ship and the user picks one in Lyrics settings:
//
//   kYTMUDuetOff      nothing
//   kYTMUDuetAlign    the second voice goes right-aligned, a shared line sits
//                     centred (drives lyricLabel.textAlignment, via
//                     YTMUVoiceAlignment below)
//   kYTMUDuetLabel    a small caps marker above the line, printed only where the
//                     singer changes (drives singerLabel)
//
// Default is ALIGN: the user picked it over the label on sight, then asked for
// the label back as a setting. The two are mutually exclusive at the single
// decision point -- YTMUVoiceAlignment returns Natural outside align mode -- so
// a row is never both right-aligned and carrying a marker.
// ---------------------------------------------------------------------------
typedef NS_ENUM(NSInteger, YTMUDuetDisplay) {
    kYTMUDuetOff = 0,
    kYTMUDuetAlign = 1,
    kYTMUDuetLabel = 2,
};

// Read from the local YTMUltimate pref dictionary, NOT the server app-settings
// table -- it is a per-device display choice like lyricsFullscreenAutoOpen, and
// there is no YTMUAppSettingInt to call (that was invented and does not exist).
// Cached behind NSUserDefaultsDidChangeNotification because -configureCell asks
// on every row on every activation change, and dictionaryForKey: is a
// deserialisation each time.
static YTMUDuetDisplay YTMUDuetDisplayMode(void) {
    static dispatch_once_t once;
    static BOOL dirty = YES;
    static YTMUDuetDisplay cached = kYTMUDuetAlign;
    dispatch_once(&once, ^{
        [[NSNotificationCenter defaultCenter]
            addObserverForName:NSUserDefaultsDidChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) { dirty = YES; }];
    });
    if (dirty) {
        id v = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"][@"lyricsDuetDisplay"];
        NSInteger n = [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : kYTMUDuetAlign;
        if (n < kYTMUDuetOff || n > kYTMUDuetLabel) n = kYTMUDuetAlign;
        cached = (YTMUDuetDisplay)n;
        dirty = NO;
    }
    return cached;
}

// Lyrics style (Settings > Lyrics > Display): Vitrine / Apple Music /
// ("Spotify" in this project means the Vitrine mod, itself Apple-
// Music-referencing -- not stock Spotify.)
// braccato. braccato (better-lyrics/braccato, MIT) was the original
// reference for this tweak's lyric rendering -- the parity block above
// (37% rest, distance ladder, highlight fades, instrumental wave) is
// derived from it -- so braccato is the default and the existing look.
// Vitrine flattens the ladder and drops the pop; Apple Music goes big
// and bold with a hard active/inactive split. Chrome stays the merged
// Spotify-shaped page in all three; the style drives the lyric rows.
typedef NS_ENUM(NSInteger, YTMULyricsStyle) {
    kYTMULyricsStyleVitrine = 0,
    kYTMULyricsStyleAppleMusic = 1,
    kYTMULyricsStyleBraccato = 2,
};
static YTMULyricsStyle YTMULyricsStyleMode(void) {
    static dispatch_once_t once;
    static BOOL dirty = YES;
    static YTMULyricsStyle cached = kYTMULyricsStyleBraccato;
    dispatch_once(&once, ^{
        [[NSNotificationCenter defaultCenter]
            addObserverForName:NSUserDefaultsDidChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) { dirty = YES; }];
    });
    if (dirty) {
        id v = [[NSUserDefaults standardUserDefaults]
            dictionaryForKey:@"YTMUltimate"][@"lyricsStyle"];
        NSInteger n = [v respondsToSelector:@selector(integerValue)]
            ? [v integerValue] : kYTMULyricsStyleBraccato;
        if (n < kYTMULyricsStyleVitrine || n > kYTMULyricsStyleBraccato)
            n = kYTMULyricsStyleBraccato;
        cached = (YTMULyricsStyle)n;
        dirty = NO;
    }
    return cached;
}
static CGFloat YTMULyricsStyleFontMax(void) {
    switch (YTMULyricsStyleMode()) {
        case kYTMULyricsStyleVitrine: return 30.0;
        case kYTMULyricsStyleAppleMusic: return 36.0;
        default: return 34.0;
    }
}
static CGFloat YTMUStylePopScale(void) {
    switch (YTMULyricsStyleMode()) {
        case kYTMULyricsStyleVitrine: return 1.0;
        case kYTMULyricsStyleAppleMusic: return 1.03;
        default: return YTMUPopScale;
    }
}
static CGFloat YTMUDistanceAlphaForStep(NSInteger step) {
    // Floors raised (build 547 video): the ladder multiplies the ink
    // alpha in configureCell, so the old tails compounded into
    // near-invisible distant lines. Apple keeps the hard split its
    // style is defined by, but its floor is readable now.
    static const CGFloat spotify[6] = {1.0, 0.96, 0.92, 0.88, 0.84, 0.80};
    static const CGFloat apple[6]   = {1.0, 0.62, 0.55, 0.50, 0.46, 0.42};
    const CGFloat *ladder = YTMUDistanceLadder;
    if (YTMULyricsStyleMode() == kYTMULyricsStyleVitrine) ladder = spotify;
    else if (YTMULyricsStyleMode() == kYTMULyricsStyleAppleMusic) ladder = apple;
    if (step < 0) step = 0;
    if (step > YTMUDistanceLadderSteps) step = YTMUDistanceLadderSteps;
    return ladder[step];
}

// Inactive ink per style. This alpha is multiplied by the distance
// ladder (contentView.alpha), so it must start high: the old flat
// 0.62 lyric / 0.52 translation compounded to ~0.40 / ~0.33 on a
// distant row, which is the dim sheet in the device video.
static CGFloat YTMUInactiveLyricAlpha(void) {
    switch (YTMULyricsStyleMode()) {
        case kYTMULyricsStyleVitrine: return 0.80;
        case kYTMULyricsStyleAppleMusic: return 0.58;
        default: return 0.74;
    }
}
static CGFloat YTMUInactiveTransAlpha(void) {
    switch (YTMULyricsStyleMode()) {
        case kYTMULyricsStyleVitrine: return 0.70;
        case kYTMULyricsStyleAppleMusic: return 0.52;
        default: return 0.64;
    }
}

// Pinyin / romanization, off unless asked for.
//
// The payload key is `romanization` and it arrives from three places (TTML
// x-roman, a <transliterations> block, an LRC-style provider), so a Mandarin or
// Cantonese track gets a line of Latin letters under EVERY row whether the reader
// wanted one or not -- and on a wbw line it is a fourth stacked line competing
// with the lyric, the cue and the translation. It is data, not decoration: the
// reading only helps if you are learning the line or cannot read the script, so
// it is a switch, defaulting OFF like the duet marker was before the user asked
// for it back.
static BOOL YTMULyricsShowRomanization(void) {
    static dispatch_once_t once;
    static BOOL dirty = YES;
    static BOOL cached = NO;
    dispatch_once(&once, ^{
        [[NSNotificationCenter defaultCenter]
            addObserverForName:NSUserDefaultsDidChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) { dirty = YES; }];
    });
    if (dirty) {
        id v = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"][@"lyricsShowRomanization"];
        cached = (v != nil && v != NSNull.null) ? [v boolValue] : NO;
        dirty = NO;
    }
    return cached;
}

// The voice a line is sung by, as a comparable key, or nil when the file said
// nothing about it. `duet` is its own key rather than "singer 1 as well": both
// voices on one line is a different fact from either of them singing it.
//
// The server fills these in from the TTML's ttm:agent (server/parsers_ttml.py),
// nearest-wins over <p> -> <div> -> <body>. `singer` is an INDEX into the person
// agents declared in <head>, and the file gives no names -- the agents are empty
// elements -- so this never invents one.
static NSString *YTMUSingerVoiceKey(NSDictionary *lyric) {
    if (![lyric isKindOfClass:[NSDictionary class]]) return nil;
    if ([lyric[@"duet"] boolValue]) return @"both";
    id s = lyric[@"singer"];
    if (![s isKindOfClass:[NSNumber class]]) return nil;
    return [NSString stringWithFormat:@"p%ld", (long)[s integerValue]];
}

// Marker text for one row. The NUMBER is all the file gives us.
static NSString *YTMUSingerMarkerText(NSDictionary *lyric) {
    if ([lyric[@"duet"] boolValue]) return LOC(@"LYRICS_SINGER_BOTH");
    id s = lyric[@"singer"];
    if (![s isKindOfClass:[NSNumber class]]) return nil;
    NSInteger idx = [s integerValue];
    if (idx < 0 || idx > 15) return nil;
    return [NSString stringWithFormat:LOC(@"LYRICS_SINGER_N"), (long)(idx + 1)];
}

// ---------------------------------------------------------------------------
// Duet display is ALIGNMENT and nothing else: the second voice's lines go
// right-aligned and a shared line sits centred. See YTMUVoiceAlignment below,
// which -configureCell: applies to all three labels plus the instrumental
// ribbon.
//
// The alternative was a small caps "Singer 2" marker above the line, printed
// only where the singer changes. Its scaffolding was built and then removed: the
// user picked alignment on sight, and keeping the label meant a fourth vertical
// padding constraint on every row, a marker that had to be collapsed to zero
// height to stay out of a solo track's layout, and two localized strings, all
// for nothing. Do not re-add it without asking.
//
// The data is on the wire either way: server/parsers_ttml.py fills `singer` and
// `duet` in from the TTML's ttm:agent (commit 72225e9), so nothing server-side
// needs revisiting.

// The instrumental ribbon, as a pair of shapes. BOTH must have identical command
// structure -- same move, same four quads, same two lines, same close -- because
// CoreAnimation only interpolates between two CGPaths whose command sequences
// match. A mismatched pair snaps at the halfway point instead of flowing
// (braccato says the same of its own path() pair).
//
// Proportions are braccato's `M -4 3 Q 1 2 5 3 Q 10 4 14 3 Q 18 2 22 3 Q 26 4
// 30 3 L 30 4 L -4 4 Z`, mapped onto x in [0, width] and y in [0, amp] with y
// growing downward so y = amp is the baseline the wave flattens onto.
static UIBezierPath *YTMUWavePath(CGFloat width, CGFloat amp, BOOL high) {
    UIBezierPath *p = [UIBezierPath bezierPath];
    CGFloat w = MAX(width, 2.0);
    CGFloat a = MAX(amp, 2.0);
    CGFloat mid = a * 0.5;
    CGFloat crestY = high ? 0.0 : a;
    CGFloat troughY = high ? a : 0.0;
    [p moveToPoint:CGPointMake(0.0, mid)];
    [p addQuadCurveToPoint:CGPointMake(w * 0.2647, mid) controlPoint:CGPointMake(w * 0.1470, crestY)];
    [p addQuadCurveToPoint:CGPointMake(w * 0.5290, mid) controlPoint:CGPointMake(w * 0.4118, troughY)];
    [p addQuadCurveToPoint:CGPointMake(w * 0.7647, mid) controlPoint:CGPointMake(w * 0.6470, crestY)];
    [p addQuadCurveToPoint:CGPointMake(w * 1.0000, mid) controlPoint:CGPointMake(w * 0.8820, troughY)];
    [p addLineToPoint:CGPointMake(w, a)];
    [p addLineToPoint:CGPointMake(0.0, a)];
    [p closePath];
    return p;
}

// --- Break dots (instrumental gaps of seven seconds or more) --------------
// Ported from the spoti.pw reference (SGRKaraokeBreakView): three circles that
// wait, fade in, breathe, fill in the next line's reading order, then swell
// and collapse before the next line takes the anchor back. Constants are the
// reference's, converted to ms. YTMU evaluates the timeline procedurally from
// the extrapolated media clock instead of baking CAKeyframeAnimation pairs
// onto a layer clock: the tick already visits the active row every frame, the
// cost is three tiny layers' worth of property writes, and the reference's two
// clock behaviours fall out for free -- a paused player freezes the clock, so
// the dots hold; a seek moves the clock, so the dots re-land instantly.
static const double YTMUBreakDotsMinMs = 7000.0;   // kBreakMinMs
static const double YTMUBreakWaitMs = 250.0;       // silence before anything moves
static const double YTMUBreakFadeInMs = 160.0;     // group alpha 0 -> base
static const double YTMUBreakScaleInMs = 400.0;    // easeOutExpo up into the breath
static const double YTMUBreakBreathLow = 0.85;
static const double YTMUBreakBreathHigh = 1.12;
static const double YTMUBreakBreathHalfMs = 4000.0;  // half of the 8s cosine
static const double YTMUBreakOutMs = 350.0;        // swell + shrink
static const double YTMUBreakSwellShare = 0.35;    // of the exit spent swelling
static const double YTMUBreakCollapseMs = 500.0;   // gone this long before the next line
static const double YTMUBreakDotAlpha = 0.30;      // resting ink (the reference's kDimAlpha)
static const double YTMUBreakSwellScale = 1.20;

// The breathing scale: a cosine between kLow and kHigh with the phase chosen
// so the cycle sits at its SMALL end exactly when the exit begins -- the swell
// then launches from the bottom, which is what makes breath and swell read as
// one motion (the reference's "phase-shifted so a cycle ends small").
static CGFloat YTMUBreakBreathScale(double exitStartMs, double tMs) {
    double mid = (YTMUBreakBreathLow + YTMUBreakBreathHigh) * 0.5;
    double amp = (YTMUBreakBreathHigh - YTMUBreakBreathLow) * 0.5;
    double x = (tMs - (exitStartMs - YTMUBreakBreathHalfMs)) / YTMUBreakBreathHalfMs * M_PI;
    return (CGFloat)(mid + amp * cos(x));
}

// First strong character decides, the way the reference's readsRightToLeft
// does: Hebrew/Arabic and friends point right, Latin/Greek/Cyrillic/CJK point
// left; digits, punctuation and spaces are neutral and skipped. Used only for
// the dots' fill order, so a coarse scan bounded to the first 64 chars is all
// the question needs.
static BOOL YTMUTextReadsRightToLeft(NSString *text) {
    if (text.length == 0) return NO;
    NSUInteger n = MIN((NSUInteger)64, text.length);
    for (NSUInteger i = 0; i < n; i++) {
        unichar c = [text characterAtIndex:i];
        if ((c >= 0x0590 && c <= 0x08FF) ||   // Hebrew .. Arabic, Thaana, N'Ko
            (c >= 0xFB50 && c <= 0xFDFF) ||   // Arabic presentation forms
            (c >= 0xFE70 && c <= 0xFEFF)) return YES;
        if ((c >= 0x0041 && c <= 0x007A) ||   // Latin
            (c >= 0x00C0 && c <= 0x024F) ||   // Latin extended
            (c >= 0x0370 && c <= 0x058F) ||   // Greek .. Armenian
            (c >= 0x0400 && c <= 0x04FF) ||   // Cyrillic
            (c >= 0x2E80 && c <= 0x9FFF) ||   // CJK radicals, kana, ideographs
            (c >= 0xAC00 && c <= 0xD7AF)) return NO;  // hangul
    }
    return NO;
}

@interface YTMULyricsCell (SheetRows)
// Returns YES when the row's height state actually changed, so the caller can
// ask the table to re-measure the self-sizing row.
- (BOOL)ytmu_setRowCollapsed:(BOOL)collapsed;
// (Re)arms the wave's repeating path animation. Defined below -layoutSubviews,
// which calls it, and declared here so that call is not an implicit method
// lookup.
- (void)ytmu_armWaveOscillation;
- (void)ytmu_arrivalPop;
// The break dots' layers, created on first use, and their static placement
// (size/position only -- the tick owns opacity and scale). Same reason as
// -ytmu_armWaveOscillation above.
- (void)ytmu_ensureBreakDots;
- (void)ytmu_layoutBreakDots;
@end

@implementation YTMULyricsCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.selectionStyle = UITableViewCellSelectionStyleNone;

        self.lyricLabel = [[UILabel alloc] init];
        self.lyricLabel.numberOfLines = 0;
        self.lyricLabel.lineBreakMode = NSLineBreakByWordWrapping;
        self.lyricLabel.font = [UIFont boldSystemFontOfSize:YTMULyricMainFontSize()];
        self.lyricLabel.textColor = YTMULyricInk(YTMUInactiveLyricAlpha(), YTMUInactiveLyricAlpha(), self.contentView);
        self.lyricLabel.layer.shadowColor = YTMULyricShadow(self.contentView).CGColor;
        self.lyricLabel.layer.shadowOffset = CGSizeMake(0, 2);
        self.lyricLabel.layer.shadowRadius = 4.0;
        self.lyricLabel.layer.masksToBounds = NO;
        // Rasterize text+shadow once per content change instead of
        // re-rendering the shadow every tick while the wipe mask animates
        // (the mask composites on top of the cached bitmap, cheaply).
        self.lyricLabel.layer.shouldRasterize = YES;
        self.lyricLabel.layer.rasterizationScale = [UIScreen mainScreen].scale;
        self.lyricLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:self.lyricLabel];

        self.wipeLabel = [[UILabel alloc] init];
        self.wipeLabel.numberOfLines = 0;
        self.wipeLabel.lineBreakMode = NSLineBreakByWordWrapping;
        self.wipeLabel.font = [UIFont boldSystemFontOfSize:YTMULyricMainFontSize()];
        self.wipeLabel.textColor = YTMULGLyricAccent(YTMUBgIsLight(self.contentView));
        // No layer shadow on the reveal layer. There WAS a highlight glow here (see the
        // note by the constants) and it had to go: a mask clips a shadow to its
        // own shape, so a blurred "halo" could only ever render as a hard-edged
        // rectangle, and animating its radius re-rendered the line every tick.
        // The downward drop that keeps the bright text readable over artwork
        // lives in the attributed string's NSShadow, where it belongs.
        self.wipeLabel.layer.shadowRadius = 0.0;
        self.wipeLabel.layer.shadowOpacity = 0.0;
        self.wipeLabel.layer.masksToBounds = NO;
        // NOT rasterized. The mask under this label changes every frame of the
        // wipe, and a rasterized cache is only regenerated when Core Animation
        // considers the layer dirty -- a mask swap is exactly the case that
        // historically does NOT mark it, so the highlight then lagged a word
        // (or a whole line) behind and snapped late. The cost of drawing the
        // attributed text + its shadow live is bounded to the rows in the
        // active set, which is one or two.
        self.wipeLabel.layer.shouldRasterize = NO;
        self.wipeLabel.translatesAutoresizingMaskIntoConstraints = NO;
        self.wipeLabel.userInteractionEnabled = YES;
        [self.contentView addSubview:self.wipeLabel];

        // Word-level tap-to-seek gesture
        UITapGestureRecognizer *tapGR = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(ytmu_handleWordTap:)];
        [self.wipeLabel addGestureRecognizer:tapGR];

        self.wipeMask = [CAShapeLayer layer];
        // A mask only reads alpha, so any opaque color masks identically;
        // keep it static white (no OS-theme dependency).
        self.wipeMask.fillColor = [UIColor whiteColor].CGColor;
        self.wipeMask.frame = CGRectZero;
        // The highlight is not binary. Completed glyphs are fully opaque and
        // the currently sung edge uses a moving alpha feather. The strip's
        // colour map is CONSTANT: solid over its first half, one linear ramp
        // over the second, so the perceived edge sits at its centre. The tick
        // moves this strip; it never rebuilds the map.
        CAGradientLayer *wipeFeather = [CAGradientLayer layer];
        wipeFeather.name = @"YTMULyricsWipeFeather";
        wipeFeather.colors = @[(id)[UIColor whiteColor].CGColor,
                               (id)[UIColor whiteColor].CGColor,
                               (id)[UIColor clearColor].CGColor];
        wipeFeather.locations = @[@0.0, @0.5, @1.0];
        wipeFeather.startPoint = CGPointMake(0.0, 0.5);
        wipeFeather.endPoint = CGPointMake(1.0, 0.5);
        _wipeFeatherRTL = 0;   // matches the axes set just above
        wipeFeather.actions = @{@"position":[NSNull null], @"bounds":[NSNull null], @"frame":[NSNull null], @"hidden":[NSNull null]};
        [self.wipeMask addSublayer:wipeFeather];
        // Held, not looked up. The tick used to walk wipeMask.sublayers comparing
        // class names 120 times a second per active row to find this one layer;
        // there is exactly one and it is created right here.
        self.wipeFeather = wipeFeather;
        self.wipeLabel.layer.mask = self.wipeMask;
        _wipeProgress = 0.0;

        self.transLabel = [[UILabel alloc] init];
        self.transLabel.numberOfLines = 0;
        self.transLabel.lineBreakMode = NSLineBreakByWordWrapping;
        self.transLabel.font = [UIFont systemFontOfSize:YTMULyricTransFontSize() weight:UIFontWeightMedium];
        self.transLabel.textColor = YTMULyricInk(YTMUInactiveTransAlpha(), YTMUInactiveTransAlpha(), self.contentView);
        self.transLabel.layer.shadowColor = YTMULyricShadow(self.contentView).CGColor;
        self.transLabel.layer.shadowOffset = CGSizeMake(0, 1);
        self.transLabel.layer.shadowRadius = 2.0;
        self.transLabel.layer.shadowOpacity = 0.35;
        self.transLabel.layer.masksToBounds = NO;
        self.transLabel.layer.shouldRasterize = YES;
        self.transLabel.layer.rasterizationScale = [UIScreen mainScreen].scale;
        self.transLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:self.transLabel];

        // Instrumental-gap ribbon. A bare shape layer on the content view: it is
        // the only lyric decoration that draws its own geometry, and it is
        // present on at most one row at a time.
        self.waveLayer = [CAShapeLayer layer];
        self.waveLayer.fillColor = [UIColor clearColor].CGColor;
        self.waveLayer.strokeColor = nil;
        // Baseline-anchored so the flatten in -layoutSubviews collapses the wave
        // downward onto y = amp instead of shrinking it about its middle.
        self.waveLayer.anchorPoint = CGPointMake(0.0, 1.0);
        self.waveLayer.hidden = YES;
        _waveWidth = 0.0;
        _waveProgress = 0.0;
        // Must start at 1.0, not the CGFloat zero value: -ytmu_setDistanceAlpha:
        // early-outs when the requested value already matches, so a zero here
        // would make the FIRST ladder pass on a fresh cell a no-op for a row
        // that should be at 0.0 -- and it would stay fully bright, five lines
        // from the sung one, until something else touched it.
        _distanceAlpha = 1.0;
        [self.contentView.layer addSublayer:self.waveLayer];
        // Break dots (long instrumental gaps) start empty and lazy: the layers
        // exist only for the one row of a song that sits in a seven-second-plus
        // gap, and every key the tick writes is action-nulled so no per-frame
        // write can pick up an implicit animation (the wipeFeather's rule).
        _breakDotsActive = NO;
        _breakDotsReversed = NO;
        _breakDotsStartMs = 0.0;
        _breakDotsLenMs = 0.0;

        // Voice marker for the kYTMUDuetLabel mode. Pinned to zero height unless
        // a duet actually changes singer on this row, so a solo track -- or a
        // song shown in align mode -- takes no extra vertical space at all.
        self.singerLabel = [[UILabel alloc] init];
        self.singerLabel.numberOfLines = 1;
        self.singerLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
        self.singerLabel.textColor = YTMULyricInk(0.55, 0.6, self.contentView);
        self.singerLabel.layer.shadowColor = YTMULyricShadow(self.contentView).CGColor;
        self.singerLabel.layer.shadowOffset = CGSizeMake(0, 1);
        self.singerLabel.layer.shadowRadius = 2.0;
        self.singerLabel.layer.shadowOpacity = 0.4;
        self.singerLabel.layer.masksToBounds = NO;
        self.singerLabel.layer.shouldRasterize = YES;
        self.singerLabel.layer.rasterizationScale = [UIScreen mainScreen].scale;
        self.singerLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:self.singerLabel];

        // Background cue / stage direction (payload `bg`), then the
        // romanization (payload `romanization`). Both sit between the lyric and
        // the translation, both are dimmer than the lyric, and both are pinned
        // to zero height until -configureCell finds text for them -- the same
        // trick singerLabel uses, so a track without either pays nothing.
        self.bgLabel = [[UILabel alloc] init];
        self.bgLabel.numberOfLines = 0;
        self.bgLabel.lineBreakMode = NSLineBreakByWordWrapping;
        self.bgLabel.font = [UIFont systemFontOfSize:YTMULyricCueFontSize() weight:UIFontWeightRegular];
        self.bgLabel.textColor = YTMULyricInk(0.45, 0.50, self.contentView);
        self.bgLabel.layer.shadowColor = YTMULyricShadow(self.contentView).CGColor;
        self.bgLabel.layer.shadowOffset = CGSizeMake(0, 1);
        self.bgLabel.layer.shadowRadius = 2.0;
        self.bgLabel.layer.shadowOpacity = 0.3;
        self.bgLabel.layer.masksToBounds = NO;
        self.bgLabel.layer.shouldRasterize = YES;
        self.bgLabel.layer.rasterizationScale = [UIScreen mainScreen].scale;
        self.bgLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:self.bgLabel];

        // The cue's reveal pair, over bgLabel exactly as wipeLabel sits over
        // lyricLabel. The dim copy underneath is the resting state; this one is
        // only visible where the cue's OWN mask has opened, which is what makes
        // the backing vocal light up on its own timings instead of the lead's.
        self.bgWipeLabel = [[UILabel alloc] init];
        self.bgWipeLabel.numberOfLines = 0;
        self.bgWipeLabel.lineBreakMode = NSLineBreakByWordWrapping;
        self.bgWipeLabel.font = [UIFont systemFontOfSize:YTMULyricCueFontSize() weight:UIFontWeightRegular];
        self.bgWipeLabel.textColor = YTMULyricInk(0.78, 0.72, self.contentView);
        self.bgWipeLabel.layer.shadowColor = YTMULyricShadow(self.contentView).CGColor;
        self.bgWipeLabel.layer.shadowOffset = CGSizeMake(0, 1);
        self.bgWipeLabel.layer.shadowRadius = 2.0;
        self.bgWipeLabel.layer.shadowOpacity = 0.3;
        self.bgWipeLabel.layer.masksToBounds = NO;
        // Same rule as wipeLabel: the cue's mask moves every frame it is lit,
        // so a rasterized cache would hand back stale highlight. Not rasterized.
        self.bgWipeLabel.layer.shouldRasterize = NO;
        self.bgWipeLabel.translatesAutoresizingMaskIntoConstraints = NO;
        // Never `hidden`: a hidden view is skipped by layout, so its bounds would
        // stay zero and the cue's rects could never be measured. It is shown and
        // hidden by its MASK instead -- an empty path hides the copy completely,
        // and the layer costs one composite of nothing.
        [self.contentView addSubview:self.bgWipeLabel];

        self.bgWipeMask = [CAShapeLayer layer];
        self.bgWipeMask.fillColor = [UIColor whiteColor].CGColor;
        self.bgWipeMask.frame = CGRectZero;
        // Not in the layer tree: a mask is drawn by the layer it masks, in that
        // layer's own coordinates. Adding it to contentView would only give it a
        // frame in the wrong space. No feather either -- the vocal line's moving
        // edge is what the eye tracks, and a second one on a 13pt annotation
        // competes with it.
        self.bgWipeLabel.layer.mask = self.bgWipeMask;

        self.romanLabel = [[UILabel alloc] init];
        self.romanLabel.numberOfLines = 0;
        self.romanLabel.lineBreakMode = NSLineBreakByWordWrapping;
        self.romanLabel.font = [UIFont systemFontOfSize:YTMULyricCueFontSize() weight:UIFontWeightRegular];
        self.romanLabel.textColor = YTMULyricInk(0.50, 0.55, self.contentView);
        self.romanLabel.layer.shadowColor = YTMULyricShadow(self.contentView).CGColor;
        self.romanLabel.layer.shadowOffset = CGSizeMake(0, 1);
        self.romanLabel.layer.shadowRadius = 2.0;
        self.romanLabel.layer.shadowOpacity = 0.3;
        self.romanLabel.layer.masksToBounds = NO;
        self.romanLabel.layer.shouldRasterize = YES;
        self.romanLabel.layer.rasterizationScale = [UIScreen mainScreen].scale;
        self.romanLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:self.romanLabel];

        // Content sits well in from both edges; see YTMULyricGutter* above.
        CGFloat gutterLead = YTMULyricGutterLeading();
        CGFloat gutterTrail = YTMULyricGutterTrailing();
        [NSLayoutConstraint activateConstraints:@[
            [self.lyricLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:gutterLead],
            [self.lyricLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-gutterTrail],

            [self.wipeLabel.topAnchor constraintEqualToAnchor:self.lyricLabel.topAnchor],
            [self.wipeLabel.leadingAnchor constraintEqualToAnchor:self.lyricLabel.leadingAnchor],
            [self.wipeLabel.trailingAnchor constraintEqualToAnchor:self.lyricLabel.trailingAnchor],
            [self.wipeLabel.bottomAnchor constraintEqualToAnchor:self.lyricLabel.bottomAnchor],

            [self.transLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:gutterLead],
            [self.transLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-gutterTrail],

            [self.singerLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:gutterLead],
            [self.singerLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-gutterTrail],

            [self.bgLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:gutterLead],
            [self.bgLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-gutterTrail],

            [self.bgWipeLabel.topAnchor constraintEqualToAnchor:self.bgLabel.topAnchor],
            [self.bgWipeLabel.leadingAnchor constraintEqualToAnchor:self.bgLabel.leadingAnchor],
            [self.bgWipeLabel.trailingAnchor constraintEqualToAnchor:self.bgLabel.trailingAnchor],
            [self.bgWipeLabel.bottomAnchor constraintEqualToAnchor:self.bgLabel.bottomAnchor],

            [self.romanLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:gutterLead],
            [self.romanLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-gutterTrail]
        ]];
        // The three vertical padding constraints are kept (not inline) because
        // -ytmu_setRowCollapsed: rewrites their constants: an instrumental
        // marker that is not its turn must take no vertical space. The fourth
        // one pins the translation label to zero for the same reason -- the
        // ONLY height constraint on that anchor, so nothing can conflict with it
        // and normal rows keep sizing themselves.
        NSLayoutConstraint *singerPadTop = [self.singerLabel.topAnchor
            constraintEqualToAnchor:self.contentView.topAnchor constant:YTMUSingerPadTop];
        NSLayoutConstraint *padTop = [self.lyricLabel.topAnchor
            constraintEqualToAnchor:self.singerLabel.bottomAnchor constant:YTMURowPadTop];
        // The cue and the romanization hang off the lyric, so the translation's
        // top now hangs off romanLabel instead of lyricLabel. That is the only
        // way to give a row FIVE stacked lines without a second layout pass,
        // and it costs nothing when both are flat: a zero-height label with a
        // zero constant between it and the next one is invisible.
        NSLayoutConstraint *bgGap = [self.bgLabel.topAnchor
            constraintEqualToAnchor:self.lyricLabel.bottomAnchor constant:YTMUSubRowPadGap];
        NSLayoutConstraint *romanGap = [self.romanLabel.topAnchor
            constraintEqualToAnchor:self.bgLabel.bottomAnchor constant:YTMUSubRowPadGap];
        NSLayoutConstraint *padGap = [self.transLabel.topAnchor
            constraintEqualToAnchor:self.romanLabel.bottomAnchor constant:YTMURowPadGap];
        NSLayoutConstraint *padBottom = [self.transLabel.bottomAnchor
            constraintEqualToAnchor:self.contentView.bottomAnchor constant:-YTMURowPadBottom];
        [NSLayoutConstraint activateConstraints:@[singerPadTop, padTop, bgGap,
                                                  romanGap, padGap, padBottom]];
        NSLayoutConstraint *flat = [self.transLabel.heightAnchor constraintEqualToConstant:0.0];
        flat.active = NO;
        NSLayoutConstraint *bgFlat = [self.bgLabel.heightAnchor constraintEqualToConstant:0.0];
        bgFlat.active = YES;
        NSLayoutConstraint *romanFlat = [self.romanLabel.heightAnchor constraintEqualToConstant:0.0];
        romanFlat.active = YES;
        // singerFlat does for the voice marker what `flat` does for the
        // translation label: pins it to zero height, so it starts ACTIVE and a
        // solo track costs nothing. padTop now hangs off singerLabel.bottom
        // instead of contentView.top, which is what lets a marker become its own
        // line above the lyric; its constant keeps the same meaning, so the
        // `changed` test in -ytmu_setRowCollapsed: is untouched.
        NSLayoutConstraint *singerFlat = [self.singerLabel.heightAnchor constraintEqualToConstant:0.0];
        singerFlat.active = YES;
        // SEVEN entries now, and the guard in -ytmu_setRowCollapsed: checks the
        // count. Growing this array without growing that guard is the silent way
        // to turn row collapsing off for every row in the sheet: it returns NO,
        // no constraint breaks, and the only symptom is that a collapsed
        // instrumental row keeps a full line of height. It was 5 until the
        // background cue and the romanization added bgFlat + romanFlat.
        objc_setAssociatedObject(self, @selector(ytmu_setRowCollapsed:),
                                 @[padTop, bgGap, romanGap, padGap, padBottom,
                                   flat, singerFlat, bgFlat, romanFlat],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return self;
}

// Zero-height row (an instrumental marker outside its own window) or the
// normal auto-sized one. Only the vertical padding moves, so horizontal
// gutters and the automatic row height of a normal line are untouched.
- (BOOL)ytmu_setRowCollapsed:(BOOL)collapsed {
    NSArray *pack = objc_getAssociatedObject(self, @selector(ytmu_setRowCollapsed:));
    // A count mismatch here returns NO, i.e. the row silently stops collapsing
    // -- no constraint breaks and nothing is logged -- so this number has to
    // match the array in -init exactly. It was 4 until the duet voice marker
    // added singerFlat, and 5 until the cue + romanization rows arrived.
    if (pack.count != 9) return NO;
    NSLayoutConstraint *padTop = pack[0];
    NSLayoutConstraint *bgGap = pack[1];
    NSLayoutConstraint *romanGap = pack[2];
    NSLayoutConstraint *padGap = pack[3];
    NSLayoutConstraint *padBottom = pack[4];
    NSLayoutConstraint *flat = pack[5];
    NSLayoutConstraint *singerFlat = pack[6];
    NSLayoutConstraint *bgFlat = pack[7];
    NSLayoutConstraint *romanFlat = pack[8];
    BOOL changed = (padTop.constant != (collapsed ? 0.0 : YTMURowPadTop)) || (flat.active != collapsed);
    padTop.constant = collapsed ? 0.0 : YTMURowPadTop;
    bgGap.constant = collapsed ? 0.0 : YTMUSubRowPadGap;
    romanGap.constant = collapsed ? 0.0 : YTMUSubRowPadGap;
    padGap.constant = collapsed ? 0.0 : YTMURowPadGap;
    padBottom.constant = collapsed ? 0.0 : -YTMURowPadBottom;
    if (flat.active != collapsed) flat.active = collapsed;
    // A collapsed row is an instrumental marker, which nobody sings, so the
    // voice marker goes flat with it. On expand it is left alone: -configureCell
    // sets the real marker (or nil) immediately afterwards.
    if (collapsed && (singerFlat.active == NO || self.singerLabel.text.length)) {
        self.singerLabel.text = @"";
        singerFlat.active = YES;
        changed = YES;
    }
    // Same for the cue and the romanization: an instrumental marker carries
    // neither. Left alone on expand for the same reason as the marker above.
    if (collapsed) {
        if (self.bgLabel.text.length || !bgFlat.active) {
            self.bgLabel.text = @"";
            bgFlat.active = YES;
            changed = YES;
        }
        if (self.romanLabel.text.length || !romanFlat.active) {
            self.romanLabel.text = @"";
            romanFlat.active = YES;
            changed = YES;
        }
    }
    [self setNeedsUpdateConstraints];
    [self setNeedsLayout];
    return changed;
}

// Show or clear this row's voice marker. Passing nil is the normal case and
// must be safe to call on every configure, including on a recycled cell that
// still holds the previous song's marker.
- (void)ytmu_setSingerMarker:(NSString *)text {
    BOOL show = text.length > 0;
    self.singerLabel.text = show ? text : @"";
    NSArray *pack = objc_getAssociatedObject(self, @selector(ytmu_setRowCollapsed:));
    if (pack.count != 9) return;
    NSLayoutConstraint *singerFlat = pack[6];
    // singerFlat ACTIVE == pinned to zero height, so it is active when hidden.
    if (singerFlat.active == !show) return;
    singerFlat.active = !show;
    [self setNeedsUpdateConstraints];
    [self setNeedsLayout];
}

// The background cue and the romanization for this row, from the payload's
// `bg` / `romanization`. Nil or empty for either is the normal case and must be
// safe on every configure, because cells are recycled: a row that showed a cue
// for the previous song has to give the height back or the sheet grows a blank
// line under every track that has none.
//
// Neither label is ever wiped and neither is translated. That is not a shortcut:
// the cue is a stage direction in the SONG's language, and the translate pass
// only ever sees `text`, so folding it in is what made it sing in the wrong
// language.
- (void)ytmu_setSubRowsWithBg:(NSString *)bgText roman:(NSString *)romanText {
    NSArray *pack = objc_getAssociatedObject(self, @selector(ytmu_setRowCollapsed:));
    if (pack.count != 9) return;
    NSLayoutConstraint *bgFlat = pack[7];
    NSLayoutConstraint *romanFlat = pack[8];

    BOOL bgShow = bgText.length > 0;
    BOOL romanShow = romanText.length > 0;
    self.bgLabel.text = bgShow ? bgText : @"";
    self.romanLabel.text = romanShow ? romanText : @"";

    // *_flat ACTIVE == pinned to zero height, so it is active when hidden.
    BOOL changed = NO;
    if (bgFlat.active == bgShow) { bgFlat.active = !bgShow; changed = YES; }
    if (romanFlat.active == romanShow) { romanFlat.active = !romanShow; changed = YES; }
    if (changed) {
        [self setNeedsUpdateConstraints];
        [self setNeedsLayout];
    }
}



- (void)setWipeProgress:(CGFloat)progress {
    _wipeProgress = MIN(MAX(progress, 0.0), 1.0);
    [self setNeedsLayout];
}

// --- braccato parity: the arrival/departure cross-fade -------------------------
//
// The revealed layer (wipeLabel) and the resting layer (lyricLabel) are both
// full copies of the line, so a highlight fade is just a fade between them: the
// active colour lives on the reveal layer on BOTH kinds of row now, which is
// what a line-synced row never had before (it swapped textColor, so it SNAPPED).
//
// Explicit CAAnimation rather than a UIView block, so the caller's value is the
// model value and a re-fade mid-flight retargets from what is on screen instead
// of jumping back to 0 or 1.
- (void)ytmu_fadeHighlightTo:(CGFloat)alpha duration:(NSTimeInterval)duration {
    CALayer *layer = self.wipeLabel.layer;
    CALayer *presented = (CALayer *)layer.presentationLayer;
    CGFloat from = presented ? (CGFloat)presented.opacity : (CGFloat)layer.opacity;
    [layer removeAnimationForKey:@"ytmuHighlightFade"];
    alpha = MIN(MAX(alpha, 0.0), 1.0);
    // A line that is going OUT takes its glow with it. The glow is a shadow on a
    // masked layer, so it survives the text fading away and leaves a lit patch
    // hanging over the row for the length of the fade-out and then for as long as
    // the row sits there -- which is what the finished line in the device
    // screenshots was wearing. Zeroing it here covers every exit path, including
    // the fade-in retarget below, without each caller having to remember.
    if (alpha <= 0.001) {
        [self ytmu_clearGlow];
        // The cue goes back to its resting state with the line it belongs to: a
        // half-lit backing vocal sitting under a finished line reads as a bug,
        // and the cue's timings are about to be overwritten anyway.
        self.bgWipeMask.path = nil;
    }
    if (fabs(from - alpha) < 0.001) {
        layer.opacity = (float)alpha;
        return;
    }
    CABasicAnimation *anim = [CABasicAnimation animationWithKeyPath:@"opacity"];
    anim.fromValue = @(from);
    anim.toValue = @(alpha);
    anim.duration = MAX(duration, 0.0);
    anim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    anim.fillMode = kCAFillModeForwards;
    anim.removedOnCompletion = NO;
    layer.opacity = (float)alpha;
    [layer addAnimation:anim forKey:@"ytmuHighlightFade"];
}

// Drops the animated highlight glow and the moving feather edge, and nothing
// else: the mask's own path stays, so a row that is fading out keeps the text it
// has already revealed while the halo around it goes away.
// Which word a `parts` array is on at `nowMs`, and how far through it.
//
// Extracted from the vocal line's own loop so the cue can run the identical rule
// on its own timings: same 120ms floor, same last-word clamp against the average
// of the words before it. A cue's parts are a real timing track, not a copy of
// the lead's, so it gets its own cursor -- but it must not get a second, subtly
// different definition of "where are we".
static NSInteger YTMUWordCursor(NSArray *parts, double nowMs, double *outFrac) {
    NSInteger n = (NSInteger)[parts count];
    if (n <= 0) { *outFrac = 0.0; return -1; }
    double priorDurSum = 0;
    NSInteger priorDurCount = 0;
    for (NSInteger i = 0; i < n; i++) {
        NSDictionary *p = [parts objectAtIndex:(NSUInteger)i];
        double rawDur = MAX([p[@"durationMs"] doubleValue], 1.0);
        double s = [p[@"startTimeMs"] doubleValue];
        double d = MAX(rawDur, 120.0);
        if (i == n - 1 && d > 1400.0) {
            double avg = (priorDurCount > 0) ? (priorDurSum / (double)priorDurCount) : 400.0;
            d = MIN(d, MAX(avg * 1.5, 500.0));
            d = MIN(d, 1400.0);
        } else {
            priorDurSum += d;
            priorDurCount++;
        }
        if (nowMs < s) { *outFrac = 0.0; return i; }
        if (nowMs < s + d) { *outFrac = (nowMs - s) / d; return i; }
    }
    *outFrac = 1.0;
    return n;
}

#pragma mark - the vocal line's continuous sweep

// One anchor of the sweep: at `ms` the feather's centre sits at `x`, moving at
// `slope` (x per ms). x lives in label coordinates mirrored into reveal space
// (distance from the reading edge) when the row runs right to left, so one
// direction of travel covers both. Slopes are Fritsch-Carlson, so however
// lumpy the word durations are the cursor never runs backwards and never
// overshoots a word -- that monotonicity is what replaced the per-word ramp
// that restarted (and visibly stepped backwards) at every word boundary.
typedef struct { double ms, x, slope; } YTMUSweepKnot;

static double YTMUSweepSecant(YTMUSweepKnot *k, NSUInteger i) {
    double h = k[i + 1].ms - k[i].ms;
    return (h > 0.0) ? (k[i + 1].x - k[i].x) / h : 0.0;
}

// The cursor for `nowMs`, clamped to the run's ends. Linear interval scan: a
// visual row holds a couple of dozen words at most.
static double YTMUSweepCursorAt(NSArray *knots, double nowMs) {
    NSUInteger n = [knots count];
    if (n == 0) return 0.0;
    YTMUSweepKnot a;
    [(NSValue *)[knots objectAtIndex:0] getValue:&a];
    if (nowMs <= a.ms) return a.x;
    [(NSValue *)[knots objectAtIndex:(NSUInteger)(n - 1)] getValue:&a];
    if (nowMs >= a.ms) return a.x;
    for (NSUInteger k = 0; k + 1 < n; k++) {
        YTMUSweepKnot b;
        [(NSValue *)[knots objectAtIndex:k] getValue:&a];
        [(NSValue *)[knots objectAtIndex:(NSUInteger)(k + 1)] getValue:&b];
        if (nowMs < b.ms) {
            double h = b.ms - a.ms;
            double u = (h > 0.0) ? (nowMs - a.ms) / h : 0.0;
            double u2 = u * u, u3 = u2 * u;
            return (2.0 * u3 - 3.0 * u2 + 1.0) * a.x
                 + (u3 - 2.0 * u2 + u) * h * a.slope
                 + (3.0 * u2 - 2.0 * u3) * b.x
                 + (u3 - u2) * h * b.slope;
        }
    }
    return a.x;
}

// Knots for one visual row, Fritsch-Carlson slopes included. The anchors put
// the feather's centre on a word's leading edge as the word starts and past the
// row's trailing edge as its last word ends; zero-duration words (parts that
// share a start) collapse into the previous knot by overwriting its x, the way
// spoti.pw's buildSweep does. `gidx` carries each row-local slot's GLOBAL part
// index -- starts/ends are indexed by part, and a row is a subset of the parts.
static NSArray *YTMUBuildRowKnots(const NSUInteger *gidx, NSArray *rowRects,
                                  double *starts, double *ends, BOOL rtl, CGFloat width,
                                  CGFloat feather) {
    NSUInteger count = [rowRects count];
    if (count == 0) return nil;
    double halfFeather = (double)feather * 0.5;
    YTMUSweepKnot *knots = (YTMUSweepKnot *)calloc(count + 1, sizeof(YTMUSweepKnot));
    if (!knots) return nil;
    NSUInteger kcount = 0;
    for (NSUInteger j = 0; j < count; j++) {
        CGRect r = [[rowRects objectAtIndex:j] CGRectValue];
        double lead = rtl ? (double)(width - CGRectGetMaxX(r)) : (double)CGRectGetMinX(r);
        double ms = starts[gidx[j]];
        if (j == 0) {
            // The first anchor sits half a feather BEFORE the first word's
            // leading edge, so the line opens with the ramp still outside it.
            knots[kcount++] = (YTMUSweepKnot){ms, lead - halfFeather, 0.0};
            continue;
        }
        if (kcount && ms <= knots[kcount - 1].ms) {
            // Zero-duration parts share the previous knot's time and only move
            // its x. The FIRST knot keeps its half-feather head start: it is the
            // "ramp still outside the run" anchor, and a degenerate run of words
            // at the line's opening is still the run's opening. Interior knots
            // take the plain edge -- the ramp has been inside the line for a
            // while there.
            knots[kcount - 1].x = (kcount == 1) ? (lead - halfFeather) : lead;
            continue;
        }
        knots[kcount++] = (YTMUSweepKnot){ms, lead, 0.0};
    }
    // The run ends half a feather past the last word's trailing edge, so the
    // last word is fully lit exactly when its time runs out.
    double endMs = ends[gidx[count - 1]];
    CGRect lastRect = [[rowRects objectAtIndex:(NSUInteger)(count - 1)] CGRectValue];
    double trail = rtl ? (double)(width - CGRectGetMinX(lastRect))
                       : (double)CGRectGetMaxX(lastRect);
    if (kcount && endMs <= knots[kcount - 1].ms) {
        knots[kcount - 1].x = trail + halfFeather;
    } else {
        knots[kcount++] = (YTMUSweepKnot){endMs, trail + halfFeather, 0.0};
    }
    for (NSUInteger k = 0; k < kcount; k++) {
        BOOL first = (k == 0), last = (k + 1 == kcount);
        if (first && last) break;
        if (first || last) {
            knots[k].slope = YTMUSweepSecant(knots, first ? 0 : k - 1);
            continue;
        }
        double before = YTMUSweepSecant(knots, k - 1), after = YTMUSweepSecant(knots, k);
        double h0 = knots[k].ms - knots[k - 1].ms, h1 = knots[k + 1].ms - knots[k].ms;
        knots[k].slope = MIN(MIN(2.0 * before, 2.0 * after),
                             (before * h1 + after * h0) / (h0 + h1));
    }
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:kcount];
    for (NSUInteger k = 0; k < kcount; k++) {
        [out addObject:[NSValue valueWithBytes:&knots[k] objCType:@encode(YTMUSweepKnot)]];
    }
    free(knots);
    return out;
}

// Builds the sweep's per-row knot runs from the measured word rects. A wrapped
// line knots PER VISUAL ROW because TextKit restarts x at every row: knotting
// the whole line in label coordinates would run the cursor backwards at each
// wrap. Rows above the sung one get a full-row fill instead of a word list, so
// the caller needs each row's union rect too. Word spans carry exactly
// YTMUWordCursor's clamps (the 120ms floor, the last word's stretch cap) -- the
// cue still walks YTMUWordCursor for its own clock, and the two must stay in
// step or the cue and the lead disagree about when a word is over.
static void YTMUBuildSweepRows(NSArray *parts, NSArray *rects, BOOL rtl, CGFloat width,
                               CGFloat feather, NSArray **outRowRects, NSArray **outRowKnots) {
    *outRowRects = nil;
    *outRowKnots = nil;
    NSUInteger n = [parts count];
    if (n == 0 || [rects count] != n) return;
    double *starts = (double *)calloc(n, sizeof(double));
    double *ends = (double *)calloc(n, sizeof(double));
    if (!starts || !ends) {
        free(starts);
        free(ends);
        return;
    }
    double priorDurSum = 0.0;
    NSInteger priorDurCount = 0;
    for (NSUInteger i = 0; i < n; i++) {
        NSDictionary *p = [parts objectAtIndex:i];
        double s = [p[@"startTimeMs"] doubleValue];
        double d = MAX([p[@"durationMs"] doubleValue], 120.0);
        if (i == n - 1 && d > 1400.0) {
            double avg = (priorDurCount > 0) ? (priorDurSum / (double)priorDurCount) : 400.0;
            d = MIN(d, MAX(avg * 1.5, 500.0));
            d = MIN(d, 1400.0);
        } else {
            priorDurSum += d;
            priorDurCount++;
        }
        starts[i] = s;
        ends[i] = s + d;
    }

    NSMutableArray *rowRects = [NSMutableArray array];
    NSMutableArray *rowKnots = [NSMutableArray array];
    NSMutableArray *curRects = [NSMutableArray array];   // this visual row's word rects
    NSMutableArray *curIdxs = [NSMutableArray array];    // their GLOBAL part indices
    CGFloat rowMinY = 0.0, rowMaxY = 0.0;
    for (NSUInteger i = 0; i <= n; i++) {
        CGRect r = (i < n) ? [[rects objectAtIndex:i] CGRectValue] : CGRectNull;
        BOOL startsNewRow = NO;
        if (i < n && (CGRectIsNull(r) || CGRectIsEmpty(r))) continue;   // textless part
        if ([curRects count] == 0) {
            startsNewRow = YES;
        } else if (i >= n || fabs(CGRectGetMinY(r) - rowMinY) > 10.0) {
            startsNewRow = YES;
        }
        if (startsNewRow && [curRects count] > 0) {
            // Flush the row just finished.
            NSUInteger rc = [curRects count];
            NSUInteger *gidx = (NSUInteger *)calloc(rc, sizeof(NSUInteger));
            if (gidx) {
                for (NSUInteger j = 0; j < rc; j++) {
                    gidx[j] = (NSUInteger)[[curIdxs objectAtIndex:j] integerValue];
                }
                [rowRects addObject:[NSValue valueWithCGRect:
                    CGRectMake(0, rowMinY, width, rowMaxY - rowMinY)]];
                NSArray *knots = YTMUBuildRowKnots(gidx, curRects, starts, ends, rtl, width, feather);
                [rowKnots addObject:knots ?: @[]];
                free(gidx);
            }
            [curRects removeAllObjects];
            [curIdxs removeAllObjects];
        }
        if (i >= n) break;
        if ([curRects count] == 0) {
            rowMinY = CGRectGetMinY(r);
            rowMaxY = CGRectGetMaxY(r);
        } else {
            rowMinY = MIN(rowMinY, CGRectGetMinY(r));
            rowMaxY = MAX(rowMaxY, CGRectGetMaxY(r));
        }
        [curRects addObject:[NSValue valueWithCGRect:r]];
        [curIdxs addObject:@(i)];
    }
    free(starts);
    free(ends);
    if ([rowKnots count] > 0) {
        *outRowRects = rowRects;
        *outRowKnots = rowKnots;
    }
}

// Hand this row its cue, or nil. The display string is NOT recomputed here:
// -ytmu_setSubRowsWithBg: has already put it on bgLabel, and the reveal copy is
// the same string in the same font over the same frame, so copying it is both
// cheaper and impossible to let drift.
- (void)ytmu_setCueLyric:(NSDictionary *)cue row:(NSInteger)row {
    NSArray *parts = [cue isKindOfClass:[NSDictionary class]] ? cue[@"parts"] : nil;
    // One part is not a wipe: there is no word to move on to, and a hard-edged
    // flash over a whole cue is worse than a static annotation.
    BOOL wipeable = [parts isKindOfClass:[NSArray class]] && parts.count > 1;
    _cueLyric = wipeable ? cue : nil;
    _cueRowIndex = wipeable ? row : -1;
    self.cachedCueLayoutKey = nil;
    self.cachedCueRects = nil;
    self.bgWipeLabel.text = wipeable ? self.bgLabel.text : nil;
    self.bgWipeMask.path = nil;
    [self.contentView setNeedsLayout];
}

// Hides the moving edge and stops the mask from showing any glow. It does NOT
// zero the shadow radius: the radius is a constant written once (animating it was
// what cost the frame rate) and the mask already clips the shadow to nothing
// here, so zeroing it would only mean the next activation had to write it back.
- (void)ytmu_clearGlow {
    for (CALayer *sub in self.wipeMask.sublayers) {
        if ([sub.name isEqualToString:@"YTMULyricsWipeFeather"]) sub.hidden = YES;
    }
}

// The mask that reveals everything, for a row whose highlight is not word-timed.
// Written explicitly rather than left nil: a CAShapeLayer with a nil path is not
// a documented "show all" and has behaved differently across iOS versions.
- (void)ytmu_showFullWipe {
    CALayer *feather = nil;
    for (CALayer *sub in self.wipeMask.sublayers) {
        if ([sub.name isEqualToString:@"YTMULyricsWipeFeather"]) { feather = sub; break; }
    }
    feather.hidden = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.wipeMask.frame = self.wipeLabel.bounds;
    self.wipeMask.path = [UIBezierPath bezierPathWithRect:self.wipeLabel.bounds].CGPath;
    [CATransaction commit];
}

// The arrival. Starts the reveal layer at nothing unless a fade is already in
// flight, so a line cannot simply appear at full brightness. A row whose
// fade-OUT is still running -- a fast line, or a tap-seek straight back -- is
// retargeted from whatever is actually on screen instead, which is what stops a
// visible dip on the way in.
- (void)ytmu_beginHighlightArrivalWithDuration:(NSTimeInterval)duration {
    CALayer *layer = self.wipeLabel.layer;
    if (![layer animationForKey:@"ytmuHighlightFade"]) {
        layer.opacity = 0.0;
    }
    [self ytmu_fadeHighlightTo:1.0 duration:duration];
}

// Arrival pop for line-synced rows. Scaling about the label centre
// is only aligned for a single-line slot: on a wrapped two-line row
// the enlarged copies shift against their layout slot and overlap
// neighbours (2026-12-30 recording), so wrapped rows fade only --
// final geometry identical to the non-highlight slot.
- (void)ytmu_arrivalPop {
    CGFloat lineH = self.lyricLabel.font.lineHeight;
    BOOL wrapped = lineH > 0 &&
        CGRectGetHeight(self.lyricLabel.bounds) > lineH * 1.5;
    if (UIAccessibilityIsReduceMotionEnabled() || wrapped) {
        [self ytmu_fadeHighlightTo:1.0 duration:0.0];
        return;
    }
    self.lyricLabel.alpha = YTMUPopStartAlpha;
    self.lyricLabel.transform =
        CGAffineTransformMakeScale(YTMUStylePopScale(), YTMUStylePopScale());
    self.wipeLabel.transform = self.lyricLabel.transform;
    [UIView animateWithDuration:YTMUTransitionDuration delay:0
        options:UIViewAnimationOptionCurveEaseOut
        animations:^{
            self.lyricLabel.alpha = 1.0;
            self.lyricLabel.transform = CGAffineTransformIdentity;
            self.wipeLabel.transform = CGAffineTransformIdentity;
        } completion:nil];
    [self ytmu_beginHighlightArrivalWithDuration:YTMUHighlightFadeInDuration];
}

- (void)ytmu_setDistanceAlpha:(CGFloat)alpha {
    alpha = MIN(MAX(alpha, 0.0), 1.0);
    if (fabs(alpha - self.distanceAlpha) < 0.005) return;
    _distanceAlpha = alpha;
    // contentView, not the cell: the cell's own alpha would fight
    // UITableView's selection/highlight plumbing and the row separators.
    // Disabled actions: a bare alpha write outside a transaction inherits the
    // 0.25s implicit animation, and every spacer/gap row's activation
    // re-writes every visible cell's alpha in one pass -- all of them easing
    // over 0.25s is the "flash on lines with empty gaps between them".
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.contentView.alpha = alpha;
    [CATransaction commit];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    // Wrapped rows must measure at the real slot width: without
    // preferredMaxLayoutWidth a two-line label can self-size as one
    // truncated line (the 2026-12-30 … bug), and the dim/wipe copies
    // then disagree about where the glyphs sit.
    CGFloat wrapW = CGRectGetWidth(self.contentView.bounds)
        - YTMULyricGutterLeading() - YTMULyricGutterTrailing();
    if (wrapW > 0) {
        for (UILabel *l in @[self.lyricLabel, self.wipeLabel,
                              self.transLabel, self.bgLabel,
                              self.bgWipeLabel, self.romanLabel]) {
            if (fabs(l.preferredMaxLayoutWidth - wrapW) > 0.5)
                l.preferredMaxLayoutWidth = wrapW;
        }
    }
    self.wipeMask.frame = self.wipeLabel.bounds;
    self.bgWipeMask.frame = self.bgWipeLabel.bounds;
    if (self.breakDotsActive) {
        if (!self.waveLayer.hidden) self.waveLayer.hidden = YES;
        [self ytmu_layoutBreakDots];
        return;
    }
    for (CALayer *dot in self.breakDots) {
        if (!dot.hidden) dot.hidden = YES;
    }
    if (!self.waveActive) {
        if (!self.waveLayer.hidden) self.waveLayer.hidden = YES;
        return;
    }
    CGRect lb = self.lyricLabel.bounds;
    CGFloat width = CGRectGetWidth(lb);
    CGFloat amp = (self.lyricLabel.font ? self.lyricLabel.font.pointSize : 22.0) * 0.30;
    if (width <= 2.0 || amp <= 2.0) {
        if (!self.waveLayer.hidden) self.waveLayer.hidden = YES;
        return;
    }
    self.waveLayer.hidden = NO;

    // Laid out from the label's CENTRE, never its frame: the arrival pop puts a
    // transform on this label, and a transformed view's frame is undefined.
    CGPoint lc = self.lyricLabel.center;
    CGFloat x = lc.x - width * 0.5;
    if (self.ytmu_textAlign == NSTextAlignmentRight) x = lc.x + width * 0.5 - width;
    else if (self.ytmu_textAlign == NSTextAlignmentCenter) x = lc.x - width * 0.5;

    // Geometry is rebuilt only when the width really moved: a running `path`
    // animation would otherwise keep drawing the shape it captured, and
    // rebuilding it every layout pass would restart the oscillation 60 times a
    // second.
    if (fabs(width - self.waveWidth) > 0.5) {
        self.waveWidth = width;
        [self.waveLayer removeAnimationForKey:@"ytmuWaveOscillation"];
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.waveLayer.bounds = CGRectMake(0.0, 0.0, width, amp);
        self.waveLayer.path = YTMUWavePath(width, amp, YES).CGPath;
        [CATransaction commit];
        [self ytmu_armWaveOscillation];
    }
    // braccato flattens the wave across the gap's own length, ease-in, from a
    // 1.2x overshoot at the start down to flat.
    CGFloat t = MIN(MAX(self.waveProgress, 0.0), 1.0);
    CGFloat scaleY = 1.2 * (1.0 - t * t);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.wipeMask.frame = self.wipeLabel.bounds;
    self.waveLayer.position = CGPointMake(x, lc.y);
    self.waveLayer.transform = CATransform3DMakeScale(1.0, MAX(scaleY, 0.0001), 1.0);
    [CATransaction commit];
}

// The wave breathes whether or not the audio is playing (it is a repeating
// WAAPI animation there too), so it needs no clock of ours -- which also means
// it freezes by itself when playback pauses, since the render tree stops.
- (void)ytmu_armWaveOscillation {
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    CGFloat width = self.waveLayer.bounds.size.width;
    CGFloat amp = self.waveLayer.bounds.size.height;
    if (width <= 2.0 || amp <= 2.0) return;
    CABasicAnimation *osc = [CABasicAnimation animationWithKeyPath:@"path"];
    osc.fromValue = (__bridge id)YTMUWavePath(width, amp, YES).CGPath;
    osc.toValue = (__bridge id)YTMUWavePath(width, amp, NO).CGPath;
    osc.duration = YTMUWaveOscillationDuration;
    osc.autoreverses = YES;
    osc.repeatCount = HUGE_VALF;
    osc.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [self.waveLayer addAnimation:osc forKey:@"ytmuWaveOscillation"];
}

// The dots' three layers, created on first use. A song usually has one such
// row at most, and the layers are empty, square-less and invisible until the
// layout pass sizes them -- so a cell that never sees a long break pays for
// the ivars only.
- (void)ytmu_ensureBreakDots {
    if (self.breakDots.count == 3) return;
    NSMutableArray *dots = [NSMutableArray arrayWithCapacity:3];
    for (NSInteger i = 0; i < 3; i++) {
        CALayer *dot = [CALayer layer];
        dot.hidden = YES;
        dot.actions = @{@"position": [NSNull null], @"bounds": [NSNull null],
                        @"frame": [NSNull null], @"transform": [NSNull null],
                        @"opacity": [NSNull null], @"hidden": [NSNull null]};
        [dots addObject:dot];
        [self.contentView.layer addSublayer:dot];
    }
    self.breakDots = dots;
}

// Size and place the dots. Geometry follows the reference's shares of the
// point size: a dot is half the type size tall, the gap between dots a bit
// over a quarter, the group centred on the row. The lyric label spans the
// row's full width, so its centre IS the row's centre -- read from the label,
// never the frame, because the arrival pop's transform makes frame reads
// meaningless (the same rule the wave follows).
- (void)ytmu_layoutBreakDots {
    CGFloat fontSize = self.lyricLabel.font.pointSize;
    if (fontSize <= 0.0) fontSize = YTMULyricMainFontSize();
    CGFloat side = round(fontSize * 0.5);
    if (side < 4.0) {
        for (CALayer *dot in self.breakDots) dot.hidden = YES;
        return;
    }
    CGFloat gap = round(fontSize * 0.27);
    [self ytmu_ensureBreakDots];
    CGPoint lc = self.lyricLabel.center;
    CGFloat total = side * 3.0 + gap * 2.0;
    CGFloat x = lc.x - total * 0.5;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CALayer *dot in self.breakDots) {
        dot.frame = CGRectMake(x, lc.y - side * 0.5, side, side);
        dot.cornerRadius = side * 0.5;
        x += side + gap;
    }
    [CATransaction commit];
}

- (void)ytmu_setBreakDotsActive:(BOOL)on startMs:(double)startMs lenMs:(double)lenMs
                       reversed:(BOOL)reversed color:(UIColor *)color {
    _breakDotsReversed = reversed;
    _breakDotsStartMs = startMs;
    _breakDotsLenMs = lenMs;
    if (on) {
        [self ytmu_ensureBreakDots];
        // The ink is resolved against the backdrop at configure time, where
        // the light/dark question is answerable; the tick must not need it.
        for (CALayer *dot in self.breakDots) dot.backgroundColor = color.CGColor;
    }
    if (_breakDotsActive == on) return;
    _breakDotsActive = on;
    if (!on) {
        for (CALayer *dot in self.breakDots) dot.hidden = YES;
    }
}

// Advance the dots to `nowMs` (the song clock, ms). The whole timeline is
// evaluated here, every frame the row is active, instead of being baked into
// CAKeyframeAnimation pairs on a layer clock: the tick already visits the
// active row, and both of the reference's clock behaviours fall out for free
// -- a paused player freezes the extrapolated clock, so the dots hold; a seek
// moves the clock, so the dots land on the right phase of the break at once.
- (void)ytmu_tickBreakDotsAtMs:(double)nowMs {
    if (!self.breakDotsActive || self.breakDots.count != 3) return;
    double len = self.breakDotsLenMs;
    if (len <= 0.0) return;
    double e = nowMs - self.breakDotsStartMs;   // elapsed, ms into the break
    // The exit begins no earlier than once the entry has settled, and never
    // less than kCollapse before the next line takes the anchor back.
    double exitStart = MAX(YTMUBreakWaitMs + YTMUBreakFadeInMs,
                           len - YTMUBreakCollapseMs - YTMUBreakOutMs);
    double exitEnd = exitStart + YTMUBreakOutMs;
    BOOL reduce = UIAccessibilityIsReduceMotionEnabled();

    // Group alpha: silence, fade in, hold, fade out across the exit.
    CGFloat groupA;
    if (e < YTMUBreakWaitMs) groupA = 0.0;
    else if (e < YTMUBreakWaitMs + YTMUBreakFadeInMs)
        groupA = (CGFloat)((e - YTMUBreakWaitMs) / YTMUBreakFadeInMs);
    else if (e < exitStart) groupA = 1.0;
    else groupA = (CGFloat)MAX(0.0, 1.0 - (e - exitStart) / YTMUBreakOutMs);

    // Scale: easeOutExpo into the breath, breathe, swell to 1.2x, collapse to
    // nothing. Reduce Motion drops the breath and the swell and keeps the
    // fades -- the reference's own reduce-motion shape.
    CGFloat scale;
    if (e < YTMUBreakWaitMs) {
        scale = 0.0;
    } else if (e < YTMUBreakWaitMs + YTMUBreakScaleInMs) {
        double u = (e - YTMUBreakWaitMs) / YTMUBreakScaleInMs;
        double target = reduce ? 1.0 : YTMUBreakBreathScale(exitStart, e);
        scale = (CGFloat)(target * (1.0 - pow(2.0, -10.0 * u)));
    } else if (e < exitStart) {
        scale = reduce ? 1.0 : YTMUBreakBreathScale(exitStart, e);
    } else {
        double u = MIN(1.0, (e - exitStart) / YTMUBreakOutMs);
        if (reduce) {
            scale = 1.0;
        } else if (u < YTMUBreakSwellShare) {
            double v = u / YTMUBreakSwellShare;
            scale = (CGFloat)(YTMUBreakBreathLow +
                              (YTMUBreakSwellScale - YTMUBreakBreathLow) * (1.0 - (1.0 - v) * (1.0 - v)));
        } else {
            double v = (u - YTMUBreakSwellShare) / (1.0 - YTMUBreakSwellShare);
            scale = (CGFloat)(YTMUBreakSwellScale * (1.0 - v * v));
        }
    }

    // Per-dot fill: resting ink -> full over thirds of the pre-exit span, in
    // the reading order of the line that returns after the break.
    double step = exitStart / 3.0;
    BOOL gone = e >= exitEnd;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (NSInteger i = 0; i < 3; i++) {
        // The layers are laid out left to right, so the fill order is the
        // index order for an LTR next line and the mirror for an RTL one.
        NSInteger si = self.breakDotsReversed ? (2 - i) : i;
        CALayer *dot = self.breakDots[i];
        double from = (double)si * step;
        double fill = step > 0.0 ? MIN(1.0, MAX(0.0, (e - from) / step)) : 0.0;
        CGFloat a = groupA * (CGFloat)(YTMUBreakDotAlpha + (1.0 - YTMUBreakDotAlpha) * fill);
        dot.opacity = a;
        dot.transform = CATransform3DMakeScale(scale, scale, 1.0);
        BOOL hidden = gone || scale <= 0.001 || a < 0.002;
        if (dot.hidden != hidden) dot.hidden = hidden;
    }
    [CATransaction commit];
}

- (void)clearWipe {
    _wipeProgress = 0.0;
    self.wipeLabel.text = nil;
    self.wipeLabel.attributedText = nil;
    self.wipeMask.path = nil;
    self.lastColorKey = nil;
    // The cue's reveal is per-row state for the same reason the wipe is.
    self.bgWipeMask.path = nil;
    self.cachedCueRects = nil;
    self.cachedCueLayoutKey = nil;
    // A cell is reconfigured (not only recycled) on every activation change and
    // on reloadData, so the typewriter mask has to be dropped here too --
    // otherwise a half-revealed row survives a reconfigure of the same cell.
    [self ytmu_clearType];
    // Likewise a half-finished cross-fade: the reveal layer has to go back to
    // fully opaque, or the next row to use it inherits the previous line's fade
    // and appears dim for no reason.
    [self.wipeLabel.layer removeAnimationForKey:@"ytmuHighlightFade"];
    self.wipeLabel.layer.opacity = 1.0;
    self.wipeLabel.alpha = 1.0;
    self.wipeLabel.transform = CGAffineTransformIdentity;
    self.lyricLabel.transform = CGAffineTransformIdentity;
    self.lyricLabel.alpha = 1.0;
    // The mask is what shows any glow, and it is empty here, so the constant shadow
    // radius needs no clearing: leaving it alone is what keeps the blur's
    // rasterized bitmap alive for the next line.
    [self ytmu_clearGlow];
    self.waveActive = NO;
    self.waveLayer.hidden = YES;
    // The dots are per-row state like the ribbon: a reconfigure, a reload or a
    // recycle must never carry a half-lit break into the next row.
    self.breakDotsActive = NO;
    for (CALayer *dot in self.breakDots) dot.hidden = YES;
}

- (void)prepareForReuse {
    [super prepareForReuse];
    _wipeProgress = 0.0;
    self.lyricLabel.alpha = 1.0;
    self.lyricLabel.transform = CGAffineTransformIdentity;
    self.wipeLabel.text = nil;
    self.wipeLabel.attributedText = nil;
    self.wipeMask.path = nil;
    // ...and so is the cue's timeline, or the next row inherits a backing vocal
    // that belongs to the row this cell used to be.
    _cueLyric = nil;
    self.bgWipeLabel.text = nil;
    self.bgWipeMask.path = nil;
    self.cachedCueRects = nil;
    self.cachedCueLayoutKey = nil;
    self.lyricLabel.attributedText = nil;
    self.lastColorKey = nil;
    // The glow is the mask's widening around the current word, and the radius is
    // a constant -- so a recycled row has no per-word glow state to drop.
    [self ytmu_clearGlow];
    // A collapsed (zero-height) row must never be recycled as a normal line.
    [self ytmu_setRowCollapsed:NO];
    // ...and a duet voice marker must never survive into another row, let alone
    // another song. -configureCell sets the real one on the way out.
    [self ytmu_setSingerMarker:nil];
    // A half-revealed translation must never survive into another row.
    [self ytmu_clearType];
    // Same for the highlight cross-fade, the distance ladder and the ribbon:
    // all three are per-row state a recycled cell would otherwise carry.
    [self.wipeLabel.layer removeAnimationForKey:@"ytmuHighlightFade"];
    self.wipeLabel.layer.opacity = 1.0;
    self.wipeLabel.alpha = 1.0;
    self.wipeLabel.transform = CGAffineTransformIdentity;
    _distanceAlpha = 1.0;
    self.contentView.alpha = 1.0;
    self.waveActive = NO;
    self.waveWidth = 0.0;
    [self.waveLayer removeAnimationForKey:@"ytmuWaveOscillation"];
    self.waveLayer.hidden = YES;
    // ...and the break dots' timeline: a recycled cell must not inherit
    // another row's break phase (or its RTL fill order).
    self.breakDotsActive = NO;
    self.breakDotsReversed = NO;
    self.breakDotsStartMs = 0.0;
    self.breakDotsLenMs = 0.0;
    for (CALayer *dot in self.breakDots) dot.hidden = YES;
}

- (void)ytmu_handleWordTap:(UITapGestureRecognizer *)gesture {
    CGPoint point = [gesture locationInView:self.wipeLabel];
    // Owner surface: the merged view is a superview, the legacy
    // controller is an ancestor VC. Casting _viewControllerForAncestor
    // in the merged page yields the watch controller, which answers
    // none of these selectors.
    id<YTMULyricsSurface> surface = nil;
    for (UIView *v = self.superview; v; v = v.superview) {
        if ([v conformsToProtocol:@protocol(YTMULyricsSurface)]) {
            surface = (id<YTMULyricsSurface>)v;
            break;
        }
    }
    if (!surface) {
        UIViewController *ancestor = [self _viewControllerForAncestor];
        if ([ancestor conformsToProtocol:@protocol(YTMULyricsSurface)])
            surface = (id<YTMULyricsSurface>)ancestor;
    }
    if (!surface || !surface.isSynced) return;
    NSIndexPath *indexPath = [surface.tableView indexPathForCell:self];
    if (!indexPath) return;
    NSDictionary *lyric = surface.lyrics[indexPath.row];
    NSArray *parts = lyric[@"parts"];
    if (![lyric[@"wordSynced"] boolValue] || parts.count == 0) return;
    UIFont *font = self.wipeLabel.font;
    if (!font) font = [UIFont boldSystemFontOfSize:YTMULyricMainFontSize()];
    NSArray *ranges = nil;
    NSString *display = [surface wbwDisplayTextForLyric:lyric ranges:&ranges];
    if (ranges.count == 0) return;

    // Same attribute set the wipe measures with (alignment included): the tap
    // point maps through the same layout the labels drew, so a right-aligned
    // duet row seeks the word under the finger and not its mirror.
    NSTextStorage *ts = [[NSTextStorage alloc] initWithString:display
        attributes:YTMULyricTextAttributes(font, self.ytmu_textAlign, UIColor.blackColor)];
    NSLayoutManager *lm = [[NSLayoutManager alloc] init];
    NSTextContainer *tc = [[NSTextContainer alloc] initWithSize:self.wipeLabel.bounds.size];
    tc.lineFragmentPadding = 0;
    tc.maximumNumberOfLines = 0;
    tc.lineBreakMode = NSLineBreakByWordWrapping;
    [lm addTextContainer:tc];
    [ts addLayoutManager:lm];
    [lm ensureLayoutForTextContainer:tc];
    
    NSInteger charIndex = [lm characterIndexForPoint:point inTextContainer:tc fractionOfDistanceBetweenInsertionPoints:NULL];
    for (NSInteger i = 0; i < ranges.count; i++) {
        NSRange r = [ranges[i] rangeValue];
        if (r.location != NSNotFound && r.length > 0 && NSLocationInRange(charIndex, r)) {
            NSDictionary *part = parts[i];
            double startMs = [part[@"startTimeMs"] doubleValue];
            double seekTime = startMs / 1000.0;
            [[NSNotificationCenter defaultCenter] postNotificationName:@"YTMUSeekToTime" object:@(seekTime)];
            g_currentPlaybackTime = seekTime;
            surface.clockRawTime = seekTime;
            surface.clockRawWall = CACurrentMediaTime();
            break;
        }
    }
}

@end


// ---- Shared lyrics surface core ----
// Everything in this section used to be a YTMULyricsViewController
// method. It is extracted verbatim into plain functions because the
// merged portrait page is now YTMUMergedLyricsView, a UIView in the
// player surface: Chiu's rule for the new UI is no view controller --
// not hosted, not modal, not offscreen. The controller (legacy sheet /
// embedded panel / landscape fullscreen) keeps one-line wrappers with
// the old selectors, so its behaviour is unchanged; the merged view
// calls the same functions directly. Nothing here knows which surface
// it is painting: the payload array, the table and a reference view
// (for background-derived ink) are parameters.

static void YTMUInvokeNoArgs(id obj, SEL sel) {
    if (!obj || ![obj respondsToSelector:sel]) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [obj performSelector:sel];
#pragma clang diagnostic pop
}

static NSString *YTMUNormalizedLyricText(NSString *raw) {
    if (!raw || raw.length == 0) return @"";
    NSArray *tokens = [raw componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSMutableArray *nonEmpty = [NSMutableArray array];
    for (NSString *t in tokens) {
        if (t.length > 0) [nonEmpty addObject:t];
    }
    NSString *joined = [nonEmpty componentsJoinedByString:@" "];
    NSMutableString *out = [NSMutableString stringWithCapacity:joined.length];
    for (NSUInteger i = 0; i < joined.length; i++) {
        unichar c = [joined characterAtIndex:i];
        if (c == ' ' && i > 0 && i + 1 < joined.length) {
            unichar prev = [joined characterAtIndex:i - 1];
            unichar next = [joined characterAtIndex:i + 1];
            if (YTMUIsCJKChar(prev) && YTMUIsCJKChar(next)) continue;
        }
        [out appendFormat:@"%C", c];
    }
    return out;
}
static NSString *YTMUWBWDisplayText(NSDictionary *lyric, NSArray **outRanges) {
    NSArray *parts = lyric[@"parts"];
    NSCharacterSet *wsTrim = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSMutableString *concat = [NSMutableString string];
    for (NSDictionary *p in parts) {
        NSString *rawW = (NSString *)(p[@"words"] ?: @"");
        NSString *w = [rawW stringByTrimmingCharactersInSet:wsTrim];
        if (w.length == 0) continue;
        // `space` is THREE STATES now: false = the source glued this part to
        // the previous one (a word Apple split down the middle, "foll" + "ow");
        // true = the source printed a space in front (honored VERBATIM, even
        // between two CJK glyphs -- a background cue written `皮 あざ` used to
        // lose that gap here); absent = unknown, fall back to the CJK
        // heuristic. Joining an unknown CJK pair without one is the right
        // default for the lead sheet because Apple hands each kanji its own
        // timed span -- it is only a cue whose DOCUMENT carried a space that
        // must be kept, which is exactly what "true" means.
        id sp = p[@"space"];
        BOOL known = (sp != nil && sp != NSNull.null);
        BOOL glued = known && ![sp boolValue];
        if (concat.length > 0 && !glued) {
            unichar prev = [concat characterAtIndex:concat.length - 1];
            unichar next = [w characterAtIndex:0];
            NSString *sep = known ? @" "
                : ((YTMUIsCJKChar(prev) && YTMUIsCJKChar(next)) ? @"" : @" ");
            [concat appendString:sep];
        }
        [concat appendString:w];
    }
    NSString *display = YTMUNormalizedLyricText([concat length] ? concat : lyric[@"text"]);
    if (outRanges) {
        NSMutableArray *ranges = [NSMutableArray array];
        NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
        NSUInteger cursor = 0;
        // ONE ENTRY PER PART, always. A part with no drawable text used to be
        // skipped, which shifted every later range down by one: the wipe then
        // painted word N's box over word N+1's glyphs and left a hole where the
        // hole-less word should have been. The device screenshots showed
        // exactly that -- white, then grey, then white again inside one line --
        // because the caller indexes these by part position.
        for (NSDictionary *p in parts) {
            NSString *w = [((NSString *)(p[@"words"] ?: @"")) stringByTrimmingCharactersInSet:ws];
            if (w.length == 0) {
                [ranges addObject:[NSValue valueWithRange:NSMakeRange(NSNotFound, 0)]];
                continue;
            }
            if (cursor > display.length) cursor = display.length;
            NSRange found = [display rangeOfString:w options:0 range:NSMakeRange(cursor, display.length - cursor)];
            if (found.location == NSNotFound) {
                [ranges addObject:[NSValue valueWithRange:NSMakeRange(NSNotFound, 0)]];
                continue;
            }
            [ranges addObject:[NSValue valueWithRange:found]];
            cursor = NSMaxRange(found);
            while (cursor < display.length && [ws characterIsMember:[display characterAtIndex:cursor]]) cursor++;
        }
        *outRanges = ranges;
    }
    return display;
}
static NSString *YTMUSubRowText(NSDictionary *lyric, NSString *key) {
    NSDictionary *sub = lyric[key];
    if (![sub isKindOfClass:[NSDictionary class]]) return nil;
    NSArray *parts = sub[@"parts"];
    if ([parts isKindOfClass:[NSArray class]] && parts.count > 1) {
        NSArray *ranges = nil;
        NSString *rebuilt = YTMUWBWDisplayText(sub, &ranges);
        if (rebuilt.length) {
            // Romanization parts arrive glued (space=false on every part,
            // AMLL-style syllable spans), so the rebuild printed
            // "Ifeellike" for I/feel/like. A romanization is Latin-script
            // reading aid: when the source printed NO spaces at all, the
            // parts are the words/syllables and get joined with spaces
            // (pinyin/romaji read spaced anyway). A source that printed
            // some spaces is honoured verbatim above. Text-only payloads
            // with no parts cannot be re-split safely and pass through.
            if ([key isEqualToString:@"romanization"] &&
                [rebuilt rangeOfString:@" "].location == NSNotFound) {
                NSMutableString *spaced = [NSMutableString string];
                NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
                for (id raw in parts) {
                    if (![raw isKindOfClass:[NSDictionary class]]) continue;
                    NSString *w = [raw[@"words"] isKindOfClass:[NSString class]]
                        ? [raw[@"words"] stringByTrimmingCharactersInSet:ws] : @"";
                    if (!w.length) continue;
                    if (spaced.length &&
                        ![@".,!?;:)]}'’" containsString:[w substringToIndex:1]]) {
                        [spaced appendString:@" "];
                    }
                    [spaced appendString:w];
                }
                if (spaced.length) return spaced;
            }
            return rebuilt;
        }
    }
    id text = sub[@"text"];
    if ([text isKindOfClass:[NSString class]] && [text length]) {
        return YTMUNormalizedLyricText(text);
    }
    return nil;
}
static BOOL YTMUIsInstrumentalLyric(NSDictionary *lyric) {
    if ([lyric[@"isInstrumental"] boolValue]) return YES;
    id raw = lyric[@"text"];
    if (![raw isKindOfClass:[NSString class]]) return NO;
    NSString *t = [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return [t isEqualToString:@"[instrumental]"] || [t isEqualToString:@"[MUSIC] Instrumental"];
}
static NSTextAlignment YTMUVoiceAlignment(NSDictionary *lyric) {
    if (YTMUDuetDisplayMode() != kYTMUDuetAlign) return NSTextAlignmentNatural;
    if (![lyric isKindOfClass:[NSDictionary class]]) return NSTextAlignmentNatural;
    if ([lyric[@"duet"] boolValue]) return NSTextAlignmentCenter;
    id s = lyric[@"singer"];
    if (![s isKindOfClass:[NSNumber class]]) return NSTextAlignmentNatural;
    // Anything past the lead voice goes right. A solo track has no `singer` key
    // at all (an agent that is declared but never referenced gets no key on
    // purpose), so it is untouched.
    return [s integerValue] >= 1 ? NSTextAlignmentRight : NSTextAlignmentNatural;
}

static BOOL YTMUPayloadHasMultipleVoices(NSArray *rows) {
    static NSArray *cachedRows = nil;
    static NSUInteger cachedCount = NSNotFound;
    static BOOL cachedAnswer = NO;
    if (rows != cachedRows || rows.count != cachedCount) {
        cachedRows = rows;
        cachedCount = rows.count;
        NSInteger topVoice = -1;
        BOOL anyDuet = NO;
        for (id row in rows) {
            NSString *key = YTMUSingerVoiceKey(row);
            if (!key) continue;
            if ([key isEqualToString:@"both"]) { anyDuet = YES; break; }
            // Keys are 1-based ("p1" -> 1), so anything above zero is a second
            // voice.
            topVoice = MAX(topVoice, [key integerValue]);
        }
        cachedAnswer = anyDuet || topVoice >= 1;
    }
    return cachedAnswer;
}
static NSString *YTMUSingerMarkerForRow(NSArray *lyrics, NSInteger index) {
    if (YTMUDuetDisplayMode() != kYTMUDuetLabel) return nil;
    if (!YTMUPayloadHasMultipleVoices(lyrics)) return nil;
    if (index < 0 || index >= (NSInteger)lyrics.count) return nil;
    NSString *mine = YTMUSingerVoiceKey(lyrics[index]);
    if (!mine) return nil;
    // Walk back over rows the file was silent about -- a synthetic instrumental
    // gap carries no voice -- so a gap in the middle of a run does not print a
    // duplicate marker for the voice that was already announced. Bounded:
    // gaps are short, and an unbounded walk would be O(n) per configure.
    NSInteger floorIndex = MAX((NSInteger)0, index - 16);
    for (NSInteger i = index - 1; i >= floorIndex; i--) {
        NSString *prev = YTMUSingerVoiceKey(lyrics[i]);
        if (!prev) continue;
        if ([prev isEqualToString:mine]) return nil;
        break;
    }
    return YTMUSingerMarkerText(lyrics[index]);
}
static BOOL YTMULyricHasTiming(NSDictionary *lyric) {
    if ([lyric[@"startTimeMs"] doubleValue] > 0) return YES;
    if ([lyric[@"time"] doubleValue] > 0) return YES;
    if ([lyric[@"durationMs"] doubleValue] > 0) return YES;
    if ([lyric[@"duration"] doubleValue] > 0) return YES;
    if ([lyric[@"wordSynced"] boolValue]) {
        for (NSDictionary *p in (NSArray *)lyric[@"parts"]) {
            if ([p[@"startTimeMs"] doubleValue] > 0) return YES;
        }
    }
    return NO;
}
static double YTMULyricStartMs(NSDictionary *lyric) {
    double s = [lyric[@"startTimeMs"] doubleValue];
    if (s <= 0) s = [lyric[@"time"] doubleValue] * 1000.0;
    return MAX(s, 0.0);
}
static BOOL YTMULyricAtIndexHasTiming(NSArray *lyrics, NSInteger index) {
    NSDictionary *lyric = lyrics[index];
    if (YTMULyricHasTiming(lyric)) return YES;
    // Leading [00:00.00] opener carries start 0 with no other keys; in a
    // synced list that is a real timestamp, not missing data.
    return index == 0 && YTMULyricStartMs(lyric) == 0;
}
static double YTMULyricEndMsAtIndex(NSArray *lyrics, NSInteger index) {
    if (index < 0 || index >= lyrics.count) return 0;
    NSDictionary *lyric = lyrics[index];
    // A start of exactly 0 is valid (first line at [00:00.00]); lines with
    // no timing keys at all are untimed and never active.
    if (!YTMULyricAtIndexHasTiming(lyrics, index)) return 0;
    double start = YTMULyricStartMs(lyric);
    // Explicit duration from the payload.
    double explicitEnd = 0;
    double durMs = [lyric[@"durationMs"] doubleValue];
    if (durMs <= 0) durMs = [lyric[@"duration"] doubleValue] * 1000.0;
    if (durMs > 0) explicitEnd = start + durMs;
    // Word span end for word-synced lines (same 120ms floor as the wipe).
    double wordEnd = 0;
    NSArray *parts = lyric[@"parts"];
    if ([lyric[@"wordSynced"] boolValue] && [parts count] > 0) {
        for (NSDictionary *p in parts) {
            double s = [p[@"startTimeMs"] doubleValue];
            double d = MAX([p[@"durationMs"] doubleValue], 1.0);
            d = MAX(d, 120.0);
            if (s > 0 && s + d > wordEnd) wordEnd = s + d;
        }
    }
    double explicit = MAX(explicitEnd, wordEnd);
    if (explicit > start) return explicit;
    // No explicit timing: line runs until the next line starts (sequential
    // lines never overlap, so only truly overlapping payloads multi-light).
    if (index + 1 < lyrics.count) {
        double next = YTMULyricStartMs(lyrics[index + 1]);
        if (next > start) return next;
    }
    double fallback = durMs > 0 ? durMs : 4000.0;
    return start + fallback;
}
static NSIndexSet *YTMUActiveIndexesAtMs(NSData *timingTable, NSUInteger timingCount,
                                         NSInteger lyricsCount, double nowMs) {
    NSMutableIndexSet *set = [NSMutableIndexSet indexSet];
    const double *starts = (const double *)timingTable.bytes;
    const double *ends = (const double *)timingTable.bytes + timingCount;
    NSInteger n = MIN((NSInteger)timingCount, lyricsCount);
    for (NSInteger i = 0; i < n; i++) {
        double start = starts[i];
        double end = ends[i];
        if (end <= start) continue;
        if (nowMs < start || nowMs >= end) continue;
        [set addIndex:i];
    }
    return set;
}
static NSMutableData *YTMUBuildTimingTable(NSArray *lyrics, NSUInteger *outCount) {
    NSInteger n = (NSInteger)lyrics.count;
    if (outCount) *outCount = 0;
    if (n <= 0) return [NSMutableData data];
    NSMutableData *buf = [NSMutableData dataWithLength:(NSUInteger)(n * 2 * sizeof(double))];
    double *v = (double *)buf.mutableBytes;
    for (NSInteger i = 0; i < n; i++) {
        double start = 0, end = 0;
        if (YTMULyricAtIndexHasTiming(lyrics, i)) {
            start = YTMULyricStartMs(lyrics[i]);
            end = YTMULyricEndMsAtIndex(lyrics, i);
            if (end <= start) end = 0;
        }
        v[i] = start;
        v[n + i] = end;
    }
    if (outCount) *outCount = (NSUInteger)n;
    return buf;
}


// Measured estimate so two-line rows don't scroll against a flat
// 85pt guess. Estimate only -- AutoLayout still owns actual height.
static CGFloat YTMUEstimatedRowHeight(NSArray *lyrics, NSInteger index, CGFloat tableWidth) {
    if (index < 0 || index >= (NSInteger)lyrics.count) return 85.0;
    NSDictionary *lyric = lyrics[index];
    if (YTMUIsInstrumentalLyric(lyric)) return 85.0;
    CGFloat w = MAX(80.0, tableWidth - YTMULyricGutterLeading()
                                     - YTMULyricGutterTrailing());
    NSString *display = ([lyric[@"wordSynced"] boolValue] &&
                         [(NSArray *)lyric[@"parts"] count] > 0)
        ? YTMUWBWDisplayText(lyric, NULL)
        : YTMUNormalizedLyricText(lyric[@"text"]);
    UIFont *font = [UIFont boldSystemFontOfSize:YTMULyricMainFontSize()];
    CGFloat h = YTMUSingerPadTop + YTMURowPadTop
        + YTMUVisualLineCount(display, font, w) * font.lineHeight * YTMULineTighten
        + YTMUSubRowPadGap * 2 + YTMURowPadGap + YTMURowPadBottom;
    NSString *bg = YTMUSubRowText(lyric, @"bg");
    if (bg.length)
        h += YTMUVisualLineCount(bg, [UIFont systemFontOfSize:YTMULyricCueFontSize()], w)
             * [UIFont systemFontOfSize:YTMULyricCueFontSize()].lineHeight;
    NSString *roman = YTMULyricsShowRomanization()
        ? YTMUSubRowText(lyric, @"romanization") : nil;
    if (roman.length)
        h += YTMUVisualLineCount(roman, [UIFont systemFontOfSize:YTMULyricCueFontSize()], w)
             * [UIFont systemFontOfSize:YTMULyricCueFontSize()].lineHeight;
    NSString *trans = lyric[@"translated"];
    NSString *raw = [lyric[@"text"] isKindOfClass:[NSString class]] ? lyric[@"text"] : @"";
    if (trans.length && ![trans isEqualToString:raw]) {
        UIFont *tf = [UIFont systemFontOfSize:YTMULyricTransFontSize()
                                       weight:UIFontWeightMedium];
        h += YTMUVisualLineCount(trans, tf, w) * tf.lineHeight;
    }
    return ceil(h);
}
static void YTMUScrollTableToRow(UITableView *tv, NSInteger lyricsCount, NSInteger row, BOOL instant) {
    if (row < 0 || row >= lyricsCount || !tv) return;
    // Settle pending layout first so frame/insets are final before the
    // geometry is read; a no-op when nothing is dirty. Reading rects
    // against a stale frame was one source of the offset correcting
    // itself a frame later, which read as a jump.
    [tv layoutIfNeeded];
    NSIndexPath *indexPath = [NSIndexPath indexPathForRow:row inSection:0];
    CGRect target = [tv rectForRowAtIndexPath:indexPath];
    CGFloat visible = CGRectGetHeight(tv.bounds);
    if (CGRectIsNull(target) || visible <= 1.0) {
        // Not laid out yet (or no rows): the old call is the safe fallback, it
        // asks the table to resolve the geometry itself.
        YTMUResetScrollTracking();
        [tv scrollToRowAtIndexPath:indexPath atScrollPosition:UITableViewScrollPositionMiddle animated:!instant];
        return;
    }
    UIEdgeInsets insets = tv.adjustedContentInset;
    CGFloat desired = CGRectGetMinY(target) + insets.top - visible * YTMUScrollTargetRatio;
    CGFloat lo = -insets.top;
    CGFloat hi = MAX(lo, tv.contentSize.height + insets.bottom - visible);
    desired = MIN(MAX(desired, lo), hi);
    CGPoint offset = CGPointMake(tv.contentOffset.x, desired);
    if (instant) {
        // Kill any in-flight scroll animation or it keeps driving the
        // offset toward its old destination after this set.
        [tv.layer removeAllAnimations];
        YTMUResetScrollTracking();
        [tv setContentOffset:offset animated:NO];
        return;
    }
    // Already there (or already animating to exactly there: contentOffset
    // reads the model value, i.e. the destination). Re-issuing the same
    // animation restarted the ease and read as a stutter.
    if (fabs(tv.contentOffset.y - desired) < 2.0) return;
    // A new target mid-flight RETARGETS from the presented position. The
    // old code jumped instantly in that case, and without
    // BeginFromCurrentState a retarget snapped to the previous
    // destination first -- both read as the list jumping a whole block
    // (build 547 video, ~every line change on long lines). 0.5s
    // ease-in-out: one group (lyric + translation) of travel should
    // glide, not snap; the 0.28s ease-out front-loaded the motion.
    s_scrollInFlightRow = row;
    s_scrollStartedAt = CACurrentMediaTime();
    [UIView animateWithDuration:0.5
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseInOut |
                                UIViewAnimationOptionBeginFromCurrentState |
                                UIViewAnimationOptionAllowUserInteraction
                     animations:^{ [tv setContentOffset:offset animated:NO]; }
                     completion:^(__unused BOOL finished) {
        if (finished && s_scrollInFlightRow == row) YTMUResetScrollTracking();
    }];
}
static CGFloat YTMUFitFontSizeForLines(NSArray *lyrics, CGFloat rowWidth) {
    UIFont *big = [UIFont boldSystemFontOfSize:YTMULyricsStyleFontMax()];
    NSMutableArray<NSString *> *still = [NSMutableArray array];
    for (id l in lyrics) {
        if (![l isKindOfClass:[NSDictionary class]]) continue;
        // The DISPLAY string, not `text`: a word-synced row is drawn rebuilt from
        // its parts, and that is what has to fit.
        NSString *display = nil;
        if ([l[@"wordSynced"] boolValue] && [(NSArray *)l[@"parts"] count] > 0) {
            display = YTMUWBWDisplayText(l, NULL);
        } else {
            display = YTMUNormalizedLyricText(l[@"text"]);
        }
        if (!display.length) continue;
        // A string that already fits at the largest size can never become the
        // worst case -- shrinking only makes it narrower -- so it is not a
        // candidate at all.
        if ([display sizeWithAttributes:@{NSFontAttributeName: big}].width > rowWidth) {
            [still addObject:display];
        }
    }
    if (still.count == 0) return YTMULyricsStyleFontMax();

    for (CGFloat size = YTMULyricsStyleFontMax(); size >= YTMULyricFontSizeMin - 0.001; size -= 0.5) {
        CGFloat step = floor(size * 2.0) / 2.0;
        UIFont *font = [UIFont boldSystemFontOfSize:step];
        NSMutableArray<NSString *> *next = [NSMutableArray array];
        for (NSString *t in still) {
            if (YTMUVisualLineCount(t, font, rowWidth) > YTMULyricMaxLinesPerRow) {
                [next addObject:t];
            }
        }
        if (next.count == 0) return step;
        still = next;
    }
    // The floor did not fit it. Three lines is then unavoidable without
    // truncating the text, and a wrap is the lesser evil.
    return YTMULyricFontSizeMin;
}
static CGFloat YTMUAppendRevealedWords(UIBezierPath *path, NSArray *rects, NSInteger upTo, BOOL rtl, CGFloat width);
static void YTMUApplyCueWipeToCell(YTMULyricsCell *cell, double nowMs, NSInteger cueWord, double cueFrac, UIView *refView) {
    if (!cell.cueLyric) return;
    CGFloat width = CGRectGetWidth(cell.bgWipeLabel.bounds);
    if (width <= 0) return;

    NSArray *cueRanges = nil;
    NSString *cueDisplay = YTMUWBWDisplayText(cell.cueLyric, &cueRanges);
    // The alignment is in the key because the cue inherits the row's voice
    // alignment, and a right-aligned duet row lays the same string out at a
    // different x: rects cached under the old alignment would light the wrong
    // words.
    NSString *layoutKey = [NSString stringWithFormat:@"%ld|%.1f|%ld|%@", (long)cell.cueRowIndex,
                           (double)width, (long)cell.ytmu_textAlign, cueDisplay];
    if (![layoutKey isEqualToString:cell.cachedCueLayoutKey]) {
        UIFont *font = cell.bgWipeLabel.font ?: [UIFont systemFontOfSize:YTMULyricCueFontSize()];
        // Same rule as the lead line's copies (YTMULyricTextAttributes): the
        // measuring stack and the label must lay the string out with the same
        // attributes, alignment included, or a right-aligned duet row lights
        // the mirror of the words its cue is singing.
        cell.bgWipeLabel.attributedText = [[NSAttributedString alloc]
            initWithString:cueDisplay
                attributes:YTMULyricTextAttributes(font, cell.ytmu_textAlign,
                                                   YTMULyricInk(0.5, 0.45, refView))];

        NSTextStorage *ts = [[NSTextStorage alloc] initWithString:cueDisplay
            attributes:YTMULyricTextAttributes(font, cell.ytmu_textAlign, UIColor.blackColor)];
        NSLayoutManager *lm = [[NSLayoutManager alloc] init];
        NSTextContainer *tc = [[NSTextContainer alloc] initWithSize:CGSizeMake(width, CGFLOAT_MAX)];
        tc.lineFragmentPadding = 0;
        tc.maximumNumberOfLines = 0;
        tc.lineBreakMode = NSLineBreakByWordWrapping;
        [lm addTextContainer:tc];
        [ts addLayoutManager:lm];
        [lm ensureLayoutForTextContainer:tc];

        NSMutableArray *rects = [NSMutableArray arrayWithCapacity:[cueRanges count]];
        for (NSValue *v in cueRanges) {
            NSRange r = [v rangeValue];
            if (r.location == NSNotFound || r.length == 0) {
                [rects addObject:[NSValue valueWithCGRect:CGRectNull]];
                continue;
            }
            NSRange glyphs = [lm glyphRangeForCharacterRange:r actualCharacterRange:NULL];
            CGRect b = [lm boundingRectForGlyphRange:glyphs inTextContainer:tc];
            [rects addObject:[NSValue valueWithCGRect:CGRectInset(b, -1, -1)]];
        }
        cell.cachedCueRects = rects;
        cell.cachedCueLayoutKey = layoutKey;
    }

    NSInteger cueCount = (NSInteger)[cell.cachedCueRects count];
    if (cueCount <= 0) return;
    BOOL rtl = cell.bgWipeLabel.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    UIBezierPath *cuePath = [UIBezierPath bezierPath];
    if (cueWord >= cueCount) {
        // Past the last word: the backing vocal has sung the whole cue, so the
        // bright copy stays. Same as the vocal line's end state.
        [cuePath appendPath:[UIBezierPath bezierPathWithRect:cell.bgWipeLabel.bounds]];
    } else {
        if (cueWord > 0) {
            YTMUAppendRevealedWords(cuePath, cell.cachedCueRects, cueWord, rtl, width);
        }
        CGRect wordRect = [cell.cachedCueRects[cueWord] CGRectValue];
        if (!CGRectIsNull(wordRect)) {
            CGFloat f = MIN(1.0, MAX(0.0, cueFrac));
            CGRect solid = wordRect;
            solid.size.width *= f;
            if (rtl) solid.origin.x = CGRectGetMaxX(wordRect) - solid.size.width;
            if (solid.size.width > 0.0) {
                [cuePath appendPath:[UIBezierPath bezierPathWithRect:solid]];
            }
        }
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    cell.bgWipeMask.frame = cell.bgWipeLabel.bounds;
    cell.bgWipeMask.path = cuePath.CGPath;
    [CATransaction commit];
}
static void YTMUTickCueForCell(YTMULyricsCell *cell, double nowMs, UIView *refView) {
    if (!cell.cueLyric) {
        // Also the recycle path: a cell that lost its cue must not keep drawing
        // the previous row's backing vocal through a mask nobody clears.
        if (cell.bgWipeMask.path || cell.bgWipeLabel.text) {
            cell.bgWipeMask.path = nil;
            cell.bgWipeLabel.text = nil;
            cell.cachedCueRects = nil;
            cell.cachedCueLayoutKey = nil;
        }
        return;
    }
    double cueFrac = 0.0;
    NSInteger cueWord = YTMUWordCursor(cell.cueLyric[@"parts"], nowMs, &cueFrac);
    YTMUApplyCueWipeToCell(cell, nowMs, cueWord, cueFrac, refView);
}
static void YTMUApplyWordColorsToCell(YTMULyricsCell *cell, NSDictionary *lyric, NSInteger index, double currentTime, BOOL force, UIView *refView) {
    NSArray *parts = lyric[@"parts"];
    if ([parts count] == 0) return;
    if (!YTMUWordTimingReliable(lyric)) {
        // Degenerate parts: full-line highlight, no parked feather. The
        // reveal copy may not be populated yet on the tick path, so fill
        // it from the base copy before opening the mask.
        if (!cell.wipeLabel.text.length && !cell.wipeLabel.attributedText.length) {
            cell.wipeLabel.text = cell.lyricLabel.text;
            cell.wipeLabel.textColor = YTMULGLyricAccent(YTMUBgIsLight(refView));
        }
        [cell ytmu_showFullWipe];
        return;
    }
    CGFloat width = cell.wipeLabel.bounds.size.width;
    if (width <= 0) return;
    double nowMs = currentTime * 1000.0;
    NSInteger partCount = [parts count];
    // The word cursor now only gates the rebuild (the key below); the DRAW
    // comes from the sweep's knots further down and never reads it.
    double curFrac = 1.0;
    NSInteger curWord = YTMUWordCursor(parts, nowMs, &curFrac);
    if (curWord < 0) curWord = partCount;
    if (curWord >= 0 && curWord < partCount) {
        if (curWord != cell.lastHapticPartIndex) {
            cell.lastHapticPartIndex = curWord;
            NSDictionary *p = parts[curWord];
            double dur = 0.2;
            if (p[@"startTimeMs"] && p[@"endTimeMs"]) {
                dur = ([p[@"endTimeMs"] doubleValue] - [p[@"startTimeMs"] doubleValue]) / 1000.0;
            }
            YTMUTriggerSyllableHaptic(dur);
        }
    }
    // The cue goes FIRST and on its own clock, before anything the vocal line
    // does. It cannot ride this method's cursor: an LRC [bg:] cue carries parts
    // on a LINE-synced row, which never reaches the rest of this method at all.
    YTMUTickCueForCell(cell, nowMs, refView);
    // The gate is a 4ms floor, not a quantum of the word's fraction.
    //
    // It used to be `curFrac * 24`, and that staircase was visible: 24 steps
    // across one word is a step every 17ms on a 400ms word, which on a long word
    // is a crawl. The reason for quantizing at all was to avoid rebuilding the
    // mask, but the mask re-renders every single frame anyway -- the feather
    // inside it moves -- so quantizing the PATH only ever saved the construction
    // of a handful of rectangles. It was never buying a frame; it was only
    // costing smoothness.
    //
    // 4ms is finer than any display (8.3ms at 120Hz) and still skips the rebuild
    // entirely while playback is paused or the cursor has not moved.
    NSString *key = [NSString stringWithFormat:@"%ld:%ld:%.0f", (long)index, (long)curWord, (double)width];

    // No wobble here any more. It was braccato's translateX(0.05em) with the
    // scaleX half dropped (a full-width label cannot squash one word), and a
    // transform on these two labels costs more than the whole rest of the tick:
    // the layer gives up its rasterized bitmap, so a 1.4pt sway meant
    // re-rendering a long CJK line with a shadow every frame, for a second per
    // word. See the note by the constants. What is left here is the wipe.

    if (!force && [key isEqualToString:cell.lastColorKey] &&
        (nowMs - cell.lastMaskWriteMs) < YTMUMaskWriteFloorMs) {
        return;
    }
    // NOTE: a paused player parks currentTime, so this floor also keeps a paused
    // row from rewriting an identical mask. A word that has finished entirely
    // (curWord past the end) lands here too, which is why the key carries the
    // word index: crossing into a new word must never be skipped by the floor.

    UIFont *font = cell.wipeLabel.font ?: [UIFont boldSystemFontOfSize:YTMULyricMainFontSize()];
    NSArray *ranges = nil;
    NSString *display = YTMUWBWDisplayText(lyric, &ranges);
    NSTextAlignment align = cell.ytmu_textAlign;
    // The key carries the parts ARRAY's identity as well: the sweep's knots
    // bake the parts' timings in, and a payload can swap for one with different
    // timings while index, alignment, width and the display string all stay the
    // same (a provider switch mid-song). A pointer compare is exact for that
    // and free on the ticks that do not need a rebuild.
    NSString *layoutKey = [NSString stringWithFormat:@"%ld|%ld|%.1f|%@|%p", (long)index, (long)align,
                           (double)width, display, parts];
    if (![layoutKey isEqualToString:cell.cachedWordLayoutKey]) {
        // Both copies of the line are built from ONE attribute set, so they
        // wrap identically and the mask measured against it lands on the
        // glyphs both copies draw. See YTMULyricTextAttributes for the two
        // mismatches this replaces (kern, alignment).
        cell.lyricLabel.attributedText = [[NSAttributedString alloc]
            initWithString:display
                attributes:YTMULyricTextAttributes(font, align, YTMULyricInk(0.80, 0.80, refView))];

        NSShadow *sh = [[NSShadow alloc] init];
        sh.shadowColor = YTMULyricShadow(refView);
        sh.shadowOffset = CGSizeMake(0, 2);
        sh.shadowBlurRadius = 4;
        NSMutableDictionary *bright = [YTMULyricTextAttributes(font, align,
            YTMULyricInk(1.0, 1.0, refView)) mutableCopy];
        bright[NSShadowAttributeName] = sh;
        cell.wipeLabel.attributedText = [[NSAttributedString alloc] initWithString:display attributes:bright];

        NSTextStorage *ts = [[NSTextStorage alloc] initWithString:display
            attributes:YTMULyricTextAttributes(font, align, UIColor.blackColor)];
        NSLayoutManager *lm = [[NSLayoutManager alloc] init];
        NSTextContainer *tc = [[NSTextContainer alloc] initWithSize:CGSizeMake(width, CGFLOAT_MAX)];
        tc.lineFragmentPadding = 0;
        tc.maximumNumberOfLines = 0;
        tc.lineBreakMode = NSLineBreakByWordWrapping;
        [lm addTextContainer:tc];
        [ts addLayoutManager:lm];
        [lm ensureLayoutForTextContainer:tc];

        NSMutableArray *rects = [NSMutableArray arrayWithCapacity:[ranges count]];
        for (NSValue *v in ranges) {
            NSRange r = [v rangeValue];
            if (r.location == NSNotFound || r.length == 0) {
                [rects addObject:[NSValue valueWithCGRect:CGRectNull]];
                continue;
            }
            NSRange glyphs = [lm glyphRangeForCharacterRange:r actualCharacterRange:NULL];
            CGRect b = [lm boundingRectForGlyphRange:glyphs inTextContainer:tc];
            [rects addObject:[NSValue valueWithCGRect:CGRectInset(b, -1, -2)]];
        }
        cell.cachedWordRects = rects;
        cell.cachedWordLayoutKey = layoutKey;
        // The continuous sweep's anchors, from the same measured rects. Rebuilt
        // with the layout because a knot carries both a part's time and the row
        // geometry, and the feather width is baked into every anchor's x.
        BOOL sweepRTL = cell.wipeLabel.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
        CGFloat sweepFeather = MAX(YTMUWipeFeatherMinPt, YTMUWipeFeatherFontShare * font.pointSize);
        NSArray *sweepRects = nil, *sweepKnots = nil;
        YTMUBuildSweepRows(parts, rects, sweepRTL, width, sweepFeather, &sweepRects, &sweepKnots);
        cell.cachedSweepRowRects = sweepRects;
        cell.cachedSweepRowKnots = sweepKnots;
    }
    cell.lastColorKey = key;
    cell.lastMaskWriteMs = nowMs;

    // ---- The continuous sweep ----
    // The cursor is a monotone cubic through (word start, leading edge) knots,
    // so it advances at the words' own pace across boundaries AND the spaces
    // between them without ever restarting. The old per-word feather re-centred
    // its ramp on every word -- the ramp edge jumped BACK by the ramp length at
    // each boundary and then raced forward, which is the lag between words the
    // device showed. Here the solid fill ends half a feather behind the cursor
    // and the strip's ramp is centred ON it, so the eye-tracked edge is one
    // continuous object from the first word to the last.
    BOOL rtl = cell.wipeLabel.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    CGFloat wipeW = CGRectGetWidth(cell.wipeLabel.bounds);
    NSArray *rowRects = cell.cachedSweepRowRects;
    NSArray *rowKnots = cell.cachedSweepRowKnots;
    NSUInteger rowCount = [rowRects count];
    CAGradientLayer *wipeFeather = cell.wipeFeather;
    UIBezierPath *path = [UIBezierPath bezierPath];
    if (rowCount == 0 || rowCount != [rowKnots count] || display.length == 0) {
        // Nothing sweepable (measurement failed, or a parts-only payload with
        // no glyphs): the old end state was the whole line lit, keep that.
        [path appendPath:[UIBezierPath bezierPathWithRect:cell.wipeLabel.bounds]];
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        wipeFeather.hidden = YES;
        cell.wipeMask.frame = cell.wipeLabel.bounds;
        cell.wipeMask.path = path.CGPath;
        [CATransaction commit];
        return;
    }
    double halfFeather = (double)MAX(YTMUWipeFeatherMinPt,
                                     YTMUWipeFeatherFontShare * font.pointSize) * 0.5;
    // Rows are sequential in time, so the last row whose first anchor the song
    // has passed is the row being sung.
    NSInteger activeRow = -1;
    double cursor = 0.0;
    for (NSUInteger r = 0; r < rowCount; r++) {
        NSArray *rk = [rowKnots objectAtIndex:r];
        if ([rk count] == 0) continue;
        YTMUSweepKnot k0;
        [(NSValue *)[rk objectAtIndex:0] getValue:&k0];
        if (nowMs >= k0.ms) {
            activeRow = (NSInteger)r;
            cursor = YTMUSweepCursorAt(rk, nowMs);
        }
    }
    // Past the last row's final anchor the whole line is sung.
    BOOL lineDone = NO;
    if (activeRow >= 0) {
        NSArray *lrk = [rowKnots objectAtIndex:(NSUInteger)(rowCount - 1)];
        YTMUSweepKnot kl;
        if ([lrk count] > 0) {
            [(NSValue *)[lrk objectAtIndex:(NSUInteger)([lrk count] - 1)] getValue:&kl];
            lineDone = nowMs >= kl.ms;
        } else {
            lineDone = YES;
        }
    }
    BOOL featherOn = NO;
    double featherX = 0.0;
    CGFloat featherY = 0.0, featherH = 0.0;
    if (lineDone) {
        [path appendPath:[UIBezierPath bezierPathWithRect:cell.wipeLabel.bounds]];
    } else if (activeRow >= 0) {
        // Rows the sweep has already passed light whole: the mask reads alpha,
        // and a full-width rect over an empty stretch of row reveals nothing.
        for (NSInteger r = 0; r < activeRow; r++) {
            CGRect row = [[rowRects objectAtIndex:(NSUInteger)r] CGRectValue];
            if (!CGRectIsEmpty(row)) {
                [path appendPath:[UIBezierPath bezierPathWithRect:row]];
            }
        }
        CGRect row = [[rowRects objectAtIndex:(NSUInteger)activeRow] CGRectValue];
        double solid = cursor - halfFeather;
        if (!CGRectIsEmpty(row) && solid > 0.0) {
            [path appendPath:[UIBezierPath bezierPathWithRect:
                rtl ? CGRectMake(wipeW - solid, CGRectGetMinY(row), solid, CGRectGetHeight(row))
                    : CGRectMake(0, CGRectGetMinY(row), solid, CGRectGetHeight(row))]];
        }
        // The strip rides only while its ramp still touches this row; once the
        // cursor passes the row's final anchor the fill covers everything and
        // there is no edge left to soften.
        NSArray *rk = [rowKnots objectAtIndex:(NSUInteger)activeRow];
        YTMUSweepKnot finalKnot;
        [(NSValue *)[rk objectAtIndex:(NSUInteger)([rk count] - 1)] getValue:&finalKnot];
        if (!CGRectIsEmpty(row) && cursor < finalKnot.x) {
            featherOn = YES;
            featherX = rtl ? ((double)wipeW - cursor - halfFeather) : (cursor - halfFeather);
            featherY = CGRectGetMinY(row);
            featherH = CGRectGetHeight(row);
        }
    }

    // Written INSIDE the disabled transaction: a frame change outside it takes
    // Core Animation's default 0.25s implicit animation, and the edge would
    // trail the cursor by a quarter second -- the "jump then catch up" the
    // device showed.
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    // The strip's colour map is CONSTANT now (one fixed-width ramp) and its
    // axes flip only when the row's layout direction differs from what they
    // were last set to -- the old tick rebuilt both every frame for nothing.
    if (cell.wipeFeatherRTL != (NSInteger)rtl) {
        wipeFeather.startPoint = rtl ? CGPointMake(1.0, 0.5) : CGPointMake(0.0, 0.5);
        wipeFeather.endPoint = rtl ? CGPointMake(0.0, 0.5) : CGPointMake(1.0, 0.5);
        cell.wipeFeatherRTL = (NSInteger)rtl;
    }
    if (featherOn) {
        wipeFeather.frame = CGRectMake(featherX, featherY, MAX(YTMUWipeFeatherMinPt,
            YTMUWipeFeatherFontShare * font.pointSize), featherH);
        wipeFeather.hidden = NO;
    } else {
        wipeFeather.hidden = YES;
    }
    cell.wipeMask.frame = cell.wipeLabel.bounds;
    cell.wipeMask.path = path.CGPath;
    [CATransaction commit];
}
static CGFloat YTMUWipeProgressForLyricAtIndex(NSArray *lyrics, NSInteger index, double currentTime) {
    if (index < 0 || index >= lyrics.count) return 0.0;
    NSDictionary *lyric = lyrics[index];
    double nowMs = currentTime * 1000.0;
    NSArray *parts = lyric[@"parts"];
    if ([lyric[@"wordSynced"] boolValue] && [parts count] > 0) {
        NSInteger n = [parts count];
        double priorDurSum = 0;
        NSInteger priorDurCount = 0;
        for (NSInteger i = 0; i < n; i++) {
            NSDictionary *p = parts[i];
            double s = [p[@"startTimeMs"] doubleValue];
            double rawDur = MAX([p[@"durationMs"] doubleValue], 1.0);
            double d = MAX(rawDur, 120.0);
            if (i == n - 1 && d > 1400.0) {
                double avg = (priorDurCount > 0) ? (priorDurSum / (double)priorDurCount) : 400.0;
                d = MIN(d, MAX(avg * 1.5, 500.0));
                d = MIN(d, 1400.0);
            } else {
                priorDurSum += d;
                priorDurCount++;
            }
            if (nowMs < s) return (CGFloat)i / (CGFloat)n;
            if (nowMs < s + d) {
                double frac = (nowMs - s) / d;
                return (CGFloat)((double)i + frac) / (CGFloat)n;
            }
        }
        return 1.0;
    }
    double startMs = [lyric[@"startTimeMs"] doubleValue];
    if (startMs <= 0) startMs = [lyric[@"time"] doubleValue] * 1000.0;
    double endMs = 0;
    if (index + 1 < lyrics.count) {
        NSDictionary *next = lyrics[index + 1];
        endMs = [next[@"startTimeMs"] doubleValue];
        if (endMs <= 0) endMs = [next[@"time"] doubleValue] * 1000.0;
    }
    if (endMs <= startMs) {
        double durMs = [lyric[@"durationMs"] doubleValue];
        if (durMs <= 0) durMs = [lyric[@"duration"] doubleValue] * 1000.0;
        endMs = startMs + (durMs > 0 ? durMs : 4000.0);
    }
    if (endMs <= startMs) return 1.0;
    return (CGFloat)MIN(MAX((nowMs - startMs) / (endMs - startMs), 0.0), 1.0);
}

// One attributed copy of a lyric line, same attributes for dim and
// bright so both wrap identically in every state.
static NSAttributedString *YTMULyricAttributed(NSString *text, NSTextAlignment align, UIColor *color) {
    return [[NSAttributedString alloc] initWithString:text ?: @""
        attributes:YTMULyricTextAttributes(
            [UIFont boldSystemFontOfSize:YTMULyricMainFontSize()], align, color)];
}
static void YTMUConfigureLyricCell(YTMULyricsCell *cell, NSArray *lyrics, NSInteger index, BOOL isActive, double currentTime, BOOL isSynced, UIView *refView, UITableView *tableView) {
    if (index < 0 || index >= lyrics.count) return;

    NSDictionary *lyric = lyrics[index];
    if (YTMUIsInstrumentalLyric(lyric)) {
        // Instrumental gap: a wave ribbon, shown ONLY while playback is inside
        // this row's own window (the same isActive the lyric rows use). It
        // oscillates between two shapes and flattens across the gap, which is
        // braccato's instrumental style; the old static music-note glyph is
        // gone. An untimed payload has no window at all, so the wave stays up
        // for the whole song there -- it is the only content of its row.
        // An inactive marker COLLAPSES to zero height (ytmu_setRowCollapsed:)
        // so it cannot steal a line from the lyrics; it still counts for
        // timing/active-set purposes and tapping it still seeks.
        BOOL showNote = isActive || !isSynced;
        if ([cell ytmu_setRowCollapsed:!showNote]) [tableView setNeedsLayout];
        cell.lyricLabel.attributedText = nil;
        cell.lyricLabel.text = @"";
        cell.lyricLabel.font = [UIFont boldSystemFontOfSize:YTMULyricMainFontSize()];
        cell.ytmu_textAlign = YTMUVoiceAlignment(lyric);
        cell.lyricLabel.textAlignment = cell.ytmu_textAlign;
        cell.wipeLabel.textAlignment = cell.ytmu_textAlign;
        cell.transLabel.textAlignment = cell.ytmu_textAlign;
        cell.lyricLabel.alpha = 1.0;
        cell.lyricLabel.transform = CGAffineTransformIdentity;
        cell.lyricLabel.textColor = YTMULyricInk(1.0, 1.0, refView);
        cell.lyricLabel.layer.shadowColor = YTMULyricShadow(refView).CGColor;
        cell.lyricLabel.layer.shadowOffset = CGSizeMake(0, 2);
        cell.lyricLabel.layer.shadowRadius = 4.0;
        cell.lyricLabel.layer.shadowOpacity = showNote ? 0.75 : 0.32;
        cell.lyricLabel.layer.masksToBounds = NO;
        [cell clearWipe];
        cell.transLabel.text = @"";
        cell.transLabel.hidden = YES;
        // An instrumental gap is not sung by anyone, so it never carries a voice
        // marker -- and this row may be a recycled cell still holding the
        // previous row's marker.
        [cell ytmu_setSingerMarker:nil];
        // Same for the cue / romanization rows, and for the cue's own timeline:
        // an instrumental gap is sung by nobody, and a recycled cell that kept
        // the previous row's backing vocal would light it up against the wave.
        [cell ytmu_setSubRowsWithBg:nil roman:nil];
        [cell ytmu_setCueLyric:nil row:-1];
        // A gap the server marked instrumental shows EITHER the wave ribbon --
        // five seconds up to seven is a bar rest, braccato's style -- or, at
        // seven seconds and beyond, the break dots (the reference's
        // kBreakMinMs): three circles that wait, fade in, breathe, fill in the
        // next line's reading order, then swell and collapse before the line
        // returns. The dots are ticked off the media clock in
        // -updatePlaybackTime, which is also what makes a pause hold them and
        // a seek land them. An untimed payload has no window worth breathing
        // on, so it keeps the ribbon.
        double startMs = YTMULyricStartMs(lyric);
        double endMs = YTMULyricEndMsAtIndex(lyrics, index);
        double gapMs = MAX(0.0, endMs - startMs);
        BOOL longBreak = showNote && isSynced && gapMs >= YTMUBreakDotsMinMs;
        BOOL reversed = NO;
        if (longBreak) {
            // The dots fill in the READING order of the line that comes back
            // after the break, so a Hebrew/Arabic return fills right to left.
            // Bounded walk, like the singer marker's backward one.
            NSInteger hi = MIN(index + 16, (NSInteger)lyrics.count);
            for (NSInteger i = index + 1; i < hi; i++) {
                NSDictionary *next = lyrics[i];
                if (!YTMUIsInstrumentalLyric(next)) {
                    reversed = YTMUTextReadsRightToLeft(
                        [next[@"text"] isKindOfClass:[NSString class]] ? next[@"text"] : @"");
                    break;
                }
            }
        }
        cell.waveActive = showNote && !longBreak;
        [cell ytmu_setBreakDotsActive:longBreak startMs:startMs lenMs:gapMs
                             reversed:reversed color:YTMULyricInk(1.0, 1.0, refView)];
        if (longBreak) {
            // First evaluation so the row is correct before the next tick.
            [cell ytmu_tickBreakDotsAtMs:currentTime * 1000.0];
            [cell setNeedsLayout];
        } else if (showNote) {
            // Flatten across the gap: 0 the instant it opens, 1 as it closes.
            CGFloat progress = 0.0;
            if (endMs > startMs) {
                progress = (CGFloat)((currentTime * 1000.0 - startMs) / (endMs - startMs));
            }
            cell.waveProgress = MIN(MAX(progress, 0.0), 1.0);
            cell.waveLayer.fillColor = [YTMULyricInk(1.0, 1.0, refView) CGColor];
            [cell setNeedsLayout];
        } else {
            cell.waveLayer.hidden = YES;
        }
        return;
    }
    NSString *displayText = YTMUNormalizedLyricText(lyric[@"text"]);
    // A normal line is never collapsed, whatever the cell held before it.
    [cell ytmu_setRowCollapsed:NO];
    // The voice marker, on the rows where the singer actually changes, and only
    // in label mode -- YTMUVoiceAlignment returns Natural there, so exactly one
    // of the two duet styles ever draws. Placed after the collapse call, which
    // forces the marker flat when a row collapses.
    [cell ytmu_setSingerMarker:YTMUSingerMarkerForRow(lyrics, index)];
    // The background cue and the romanization, in that order: the cue belongs to
    // the vocal line directly above it, the romanization is a reading of the
    // same line. Both come straight off the payload dict and both are nil for
    // the overwhelming majority of rows, which is why they are pinned flat.
    [cell ytmu_setSubRowsWithBg:YTMUSubRowText(lyric, @"bg")
                           roman:(YTMULyricsShowRomanization()
                                   ? YTMUSubRowText(lyric, @"romanization") : nil)];
    // ...and the cue's OWN timings, so the backing vocal wipes on its own clock
    // instead of riding the lead's. nil for the rows that have none.
    id cueRaw = lyric[@"bg"];
    [cell ytmu_setCueLyric:[cueRaw isKindOfClass:[NSDictionary class]] ? cueRaw : nil
                       row:index];
    cell.bgLabel.textAlignment = cell.ytmu_textAlign;
    cell.bgWipeLabel.textAlignment = cell.ytmu_textAlign;
    cell.romanLabel.textAlignment = cell.ytmu_textAlign;
    cell.lyricLabel.font = [UIFont boldSystemFontOfSize:YTMULyricMainFontSize()];
    cell.wipeLabel.font = [UIFont boldSystemFontOfSize:YTMULyricMainFontSize()];
    cell.transLabel.font = [UIFont systemFontOfSize:YTMULyricTransFontSize() weight:(isActive ? UIFontWeightSemibold : UIFontWeightMedium)];
    cell.ytmu_textAlign = YTMUVoiceAlignment(lyric);
    cell.lyricLabel.textAlignment = cell.ytmu_textAlign;
    cell.wipeLabel.textAlignment = cell.ytmu_textAlign;
    cell.transLabel.textAlignment = cell.ytmu_textAlign;
    BOOL hasWords = [lyric[@"wordSynced"] boolValue] && YTMUWordTimingReliable(lyric);
    if (hasWords) displayText = YTMUWBWDisplayText(lyric, NULL);
    // Device-side script conversion (existing lyricsAutoZhConvert pref):
    // Han lyric lines from a Simplified source read Traditional on a
    // Traditional target even when the server has no OpenCC. Kana lines
    // are never touched (kanji in Japanese is not Simplified Chinese).
    if (displayText.length && YTMUAutoZhConvertEnabled() && !YTMUTextHasKana(displayText)) {
        displayText = YTMUConvertSimplifiedToTraditional(displayText);
    }
    cell.lyricLabel.alpha = 1.0;
    // A reconfigure is the only place a half-finished pop or sway can be
    // dropped, and both live on the pair of copies.
    if (!CGAffineTransformIsIdentity(cell.lyricLabel.transform)) {
        cell.lyricLabel.transform = CGAffineTransformIdentity;
    }
    if (!CGAffineTransformIsIdentity(cell.wipeLabel.transform)) {
        cell.wipeLabel.transform = CGAffineTransformIdentity;
    }

    if (!isSynced) {
        cell.lyricLabel.attributedText = YTMULyricAttributed(displayText,
            cell.ytmu_textAlign, YTMULyricInk(1.0, 1.0, refView));
        cell.lyricLabel.textColor = YTMULyricInk(1.0, 1.0, refView);
        cell.lyricLabel.layer.shadowColor = YTMULyricShadow(refView).CGColor;
        cell.lyricLabel.layer.shadowOffset = CGSizeMake(0, 2);
        cell.lyricLabel.layer.shadowRadius = 4.0;
        cell.lyricLabel.layer.shadowOpacity = 0.7;
        cell.lyricLabel.layer.masksToBounds = NO;
        [cell clearWipe];

        cell.transLabel.textColor = YTMULyricInk(0.80, 0.80, refView);
    } else if (isActive) {
        if (hasWords) {
            YTMUApplyWordColorsToCell(cell, lyric, index, currentTime, YES, refView);
        } else {
            // The ACTIVE colour lives on the reveal layer on both kinds of row
            // now, so a line arriving is a cross-fade between two copies instead
            // of an instant textColor swap. This branch used to be the reason a
            // line-synced song snapped rather than faded.
            cell.lyricLabel.attributedText = YTMULyricAttributed(displayText,
                cell.ytmu_textAlign,
                YTMULyricInk(YTMUInactiveLyricAlpha(), YTMUInactiveLyricAlpha(), refView));
            cell.lyricLabel.textColor = YTMULyricInk(YTMUInactiveLyricAlpha(), YTMUInactiveLyricAlpha(), refView);
            cell.wipeLabel.attributedText = YTMULyricAttributed(displayText,
                cell.ytmu_textAlign, YTMULGLyricAccent(YTMUBgIsLight(refView)));
            cell.wipeLabel.textColor = YTMULGLyricAccent(YTMUBgIsLight(refView));
            [cell ytmu_showFullWipe];
            cell.lastColorKey = nil;
        }

        cell.lyricLabel.layer.shadowColor = YTMULyricShadow(refView).CGColor;
        cell.lyricLabel.layer.shadowOffset = CGSizeMake(0, 2);
        cell.lyricLabel.layer.shadowRadius = 4.0;
        cell.lyricLabel.layer.shadowOpacity = 0.75;
        cell.lyricLabel.layer.masksToBounds = NO;

        cell.transLabel.textColor = YTMULyricInk(0.94, 0.94, refView);
    } else {
        cell.lyricLabel.attributedText = YTMULyricAttributed(displayText,
            cell.ytmu_textAlign,
            YTMULyricInk(YTMUInactiveLyricAlpha(), YTMUInactiveLyricAlpha(), refView));
        cell.lyricLabel.textColor = YTMULyricInk(YTMUInactiveLyricAlpha(), YTMUInactiveLyricAlpha(), refView);
        cell.lyricLabel.layer.shadowOpacity = 0.32;

        // Leaving the active set FADES the highlight down instead of blanking
        // it, so a line dims rather than snaps. The revealed text is kept for
        // the length of the fade; the next reconfigure, a reload or a recycle
        // drops it through -clearWipe. The reveal now carries an ATTRIBUTED
        // string on word-synced rows, so the emptiness test reads both -- a
        // nil .text on an attributed label would have blanked the fade path.
        BOOL hasReveal = cell.wipeLabel.text.length > 0 || cell.wipeLabel.attributedText.length > 0;
        if (hasReveal) {
            [cell ytmu_fadeHighlightTo:0.0 duration:YTMUHighlightFadeOutDuration];
        } else {
            [cell clearWipe];
        }

        cell.transLabel.textColor = YTMULyricInk(YTMUInactiveTransAlpha(), YTMUInactiveTransAlpha(), refView);
    }

    NSString *translated = lyric[@"translated"];
    NSString *rawText = [lyric[@"text"] isKindOfClass:[NSString class]] ? lyric[@"text"] : @"";
    // Translation text converts unconditionally (it is already in the
    // target language; Simplified output from the model/Google is the
    // common case this pref exists for).
    if (translated.length && YTMUAutoZhConvertEnabled()) {
        translated = YTMUConvertSimplifiedToTraditional(translated);
        rawText = YTMUTextHasKana(rawText) ? rawText : YTMUConvertSimplifiedToTraditional(rawText);
    }
    // Per-song translate-off + same-language skip (Chiu 2027-01-03):
    // Chinese lyrics on a Chinese target were paraphrase-rewritten by
    // the translation pipeline. Originals only in both cases.
    if (YTMUTranslateOffForSong(g_currentVideoID) ||
        YTMULyricsTextSameLanguageAsTarget(rawText))
        translated = nil;
    if (translated && translated.length > 0 && ![translated isEqualToString:rawText]) {
        cell.transLabel.text = translated;
        cell.transLabel.hidden = NO;
    } else {
        cell.transLabel.text = @"";
        cell.transLabel.hidden = YES;
    }
}
static NSString *YTMUFormatTime(CGFloat seconds) {
    if (!(seconds > 0)) return @"0:00";
    NSInteger total = (NSInteger)seconds;
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}
// Total duration rounds, elapsed floors: the native player shows
// 2:01 for a 120.6s track while truncating the same
// currentVideoTotalMediaTime here showed 2:00 on the lyrics page.
static NSString *YTMUFormatTotalTime(CGFloat seconds) {
    if (!(seconds > 0)) return @"0:00";
    NSInteger total = (NSInteger)lround(seconds);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}
static void YTMUUpdateProgressViews(UIView *track, UIView *fill, UIView *knob,
                                    UILabel *elapsed, UILabel *total) {
    if (!track || !fill) return;
    CGFloat progress = 0;
    CGFloat totalTime = 0;
    CGFloat curTime = 0;
    if (g_activePlayer && [g_activePlayer respondsToSelector:@selector(currentVideoTotalMediaTime)]) {
        totalTime = g_activePlayer.currentVideoTotalMediaTime;
        curTime = MAX(0., g_activePlayer.currentVideoMediaTime - YTMUSingRenderLeadSeconds());
        if (totalTime > 0) progress = (CGFloat)(curTime / totalTime);
    }
    progress = MIN(1., MAX(0., progress));
    CGFloat trackW = track.bounds.size.width;
    CGFloat fillW = floor(trackW * progress);
    YTMUSetFrameIfChanged(fill, CGRectMake(0, 0, fillW, CGRectGetHeight(track.bounds)));
    if (elapsed) {
        NSString *et = YTMUFormatTime(curTime);
        if (![elapsed.text isEqualToString:et]) elapsed.text = et;
    }
    if (total) {
        NSString *tt = YTMUFormatTotalTime(totalTime);
        if (![total.text isEqualToString:tt]) total.text = tt;
    }
    if (knob) {
        CGFloat knobS = kYTMUSeekKnobSize;
        // Centre the knob ON the fill end. Clamping its left edge
        // inside the track parked the centre half a knob right of
        // the fill at 0%, which read as a detached dot floating
        // above the elapsed label (build 547 video).
        CGFloat knobX = MIN(MAX(fillW - knobS / 2.0, -knobS / 2.0),
                            MAX(-knobS / 2.0, trackW - knobS / 2.0));
        YTMUSetFrameIfChanged(knob, CGRectMake(
            track.frame.origin.x + knobX,
            track.frame.origin.y + (CGRectGetHeight(track.bounds) - knobS) / 2.0,
            knobS, knobS));
    }
}
static void YTMUApplySeekColors(UIView *track, UIView *fill, UIView *knob,
                                UILabel *elapsed, UILabel *total, UIView *refView) {
    // White ink like the player page. The old 0.22-alpha track was
    // invisible on the grey backdrop, leaving the accent knob as a
    // hollow ring detached from any track; the elapsed time took
    // the same grey accent and vanished with it.
    UIColor *accent = YTMUChromeAccent(0.30, refView);
    if (track && ![track.backgroundColor isEqual:YTMULyricInk(0.45, 0.35, refView)])
        track.backgroundColor = YTMULyricInk(0.45, 0.35, refView);
    if (fill && ![fill.backgroundColor isEqual:accent])
        fill.backgroundColor = accent;
    if (knob && ![knob.backgroundColor isEqual:YTMULyricInk(1.0, 1.0, refView)])
        knob.backgroundColor = YTMULyricInk(1.0, 1.0, refView);
    if (elapsed && ![elapsed.textColor isEqual:YTMULyricInk(0.96, 0.96, refView)])
        elapsed.textColor = YTMULyricInk(0.96, 0.96, refView);
    if (total && ![total.textColor isEqual:YTMULyricInk(0.74, 0.74, refView)])
        total.textColor = YTMULyricInk(0.74, 0.74, refView);
}

// Cached transport glyphs. These setters run from refresh/tick paths;
// rebuilding an SF Symbol image and re-setting it every call is a
// dirty-marking mutation even when nothing changed, so the images are
// built once and only swapped when the button does not already carry
// the exact cached image.
static UIImage *YTMUTransportGlyph(NSString *name, CGFloat pointSize) {
    static NSMutableDictionary *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    NSString *key = [NSString stringWithFormat:@"%@|%.0f", name, pointSize];
    UIImage *img = cache[key];
    if (!img) {
      if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration
            configurationWithPointSize:pointSize
                               weight:UIImageSymbolWeightSemibold];
        img = [[UIImage systemImageNamed:name] imageWithConfiguration:cfg];
        if (img) cache[key] = img;
      }
    }
    return img;
}
static void YTMUSetButtonGlyph(UIButton *button, UIImage *img,
                               NSString *fallbackTitle, UIColor *ink) {
    if (!button) return;
    if (img) {
        if (button.currentImage != img)
            [button setImage:img forState:UIControlStateNormal];
        if (button.currentTitle.length)
            [button setTitle:@"" forState:UIControlStateNormal];
    } else {
        if (button.currentImage)
            [button setImage:nil forState:UIControlStateNormal];
        if (![button.currentTitle isEqualToString:fallbackTitle])
            [button setTitle:fallbackTitle forState:UIControlStateNormal];
        if (![[button titleColorForState:UIControlStateNormal] isEqual:ink])
            [button setTitleColor:ink forState:UIControlStateNormal];
    }
}
static void YTMUSetPlayButtonPlaying(UIButton *button, BOOL playing, UIView *refView) {
    // Bare glyph, no filled circle (reference player: play is a plain
    // glyph over the field). Full white ink on the dark backdrop,
    // like the player page -- the merged capsule glyphs read grey
    // because prev/next never got a tint here and play inherited a
    // dimmed one from the chrome fade.
    BOOL light = YTMUBgIsLight(refView);
    UIColor *ink = light ? [UIColor blackColor] : [UIColor whiteColor];
    if (button.backgroundColor != [UIColor clearColor])
        button.backgroundColor = [UIColor clearColor];
    if (![button.tintColor isEqual:ink]) button.tintColor = ink;
    UIImage *img = YTMUTransportGlyph(playing ? @"pause.fill" : @"play.fill", 32);
    YTMUSetButtonGlyph(button, img, playing ? @"pause" : @"play", ink);
}
static void YTMUSetTransportIcons(UIButton *prevButton, UIButton *nextButton, UIButton *playButton, BOOL playing, UIView *refView) {
    // backward.end / forward.end are the prev/next-TRACK glyphs (bar +
    // triangle); plain backward/forward.fill are the double-triangle
    // rewind/fast-forward pair and read as seek, not skip.
    BOOL light = YTMUBgIsLight(refView);
    UIColor *ink = light ? [UIColor blackColor] : [UIColor whiteColor];
    UIImage *prev = YTMUTransportGlyph(@"backward.end.fill", 26)
        ?: YTMUTransportGlyph(@"backward.fill", 26);
    UIImage *next = YTMUTransportGlyph(@"forward.end.fill", 26)
        ?: YTMUTransportGlyph(@"forward.fill", 26);
    for (UIButton *b in @[prevButton, nextButton]) {
        if (b && ![b.tintColor isEqual:ink]) b.tintColor = ink;
        if (b && b.backgroundColor != [UIColor clearColor])
            b.backgroundColor = [UIColor clearColor];
    }
    YTMUSetButtonGlyph(prevButton, prev, @"prev", ink);
    YTMUSetButtonGlyph(nextButton, next, @"next", ink);
    YTMUSetPlayButtonPlaying(playButton, playing, refView);
}
static void YTMUTransportPrev(void) {
    UIViewController *np = g_activeNowPlayingVC;
    if (np && [np respondsToSelector:@selector(didTapPrevButton)]) {
        YTMUInvokeNoArgs(np, @selector(didTapPrevButton));
        sendDebugLog(@"[MUSIC] landscape prev via now-playing VC");
        return;
    }
    UIViewController *top = topMostViewController();
    if (top && [top respondsToSelector:@selector(didTapPrevButton)]) {
        YTMUInvokeNoArgs(top, @selector(didTapPrevButton));
        sendDebugLog(@"[MUSIC] landscape prev via top VC");
        return;
    }
    sendDebugLog(@"[MUSIC] landscape prev: no handler (nowPlayingVC nil or missing selector)");
}
static void YTMUTransportNext(void) {
    UIViewController *np = g_activeNowPlayingVC;
    if (np && [np respondsToSelector:@selector(didTapNextButton)]) {
        YTMUInvokeNoArgs(np, @selector(didTapNextButton));
        sendDebugLog(@"[MUSIC] landscape next via now-playing VC");
        return;
    }
    UIViewController *top = topMostViewController();
    if (top && [top respondsToSelector:@selector(didTapNextButton)]) {
        YTMUInvokeNoArgs(top, @selector(didTapNextButton));
        sendDebugLog(@"[MUSIC] landscape next via top VC");
        return;
    }
    sendDebugLog(@"[MUSIC] landscape next: no handler (nowPlayingVC nil or missing selector)");
}
static BOOL YTMUTryTapPlayPauseIn(UIView *view, NSInteger depth) {
    if (!view || depth > 8) return NO;
    if ([view isKindOfClass:[UIControl class]]) {
        NSString *label = view.accessibilityLabel.lowercaseString ?: @"";
        NSString *ident = view.accessibilityIdentifier.lowercaseString ?: @"";
        // Never forward to our own controls: the merged/landscape play
        // buttons are labelled "Play or pause" and sit inside the scanned
        // now-playing hierarchy, and their handlers call back into
        // YTMUTransportPlayPause -- matching one here would re-enter this
        // scan (unbounded when every player/VC selector is missing).
        BOOL ours = NO;
        for (id target in [(UIControl *)view allTargets]) {
            if ([NSStringFromClass([target class]) hasPrefix:@"YTMU"]) {
                ours = YES;
                break;
            }
        }
        if (!ours &&
            ([label containsString:@"pause"] || [label containsString:@"play"] ||
             [ident containsString:@"pause"] || [ident containsString:@"play"])) {
            [(UIControl *)view sendActionsForControlEvents:UIControlEventTouchUpInside];
            return YES;
        }
    }
    for (UIView *sub in view.subviews) {
        if (YTMUTryTapPlayPauseIn(sub, depth + 1)) return YES;
    }
    return NO;
}
static BOOL YTMUTransportPlayPause(BOOL isPlaying) {
    // Server Sing: the original is paused by us and a stem player owns
    // the sound, so the press drives the stem (VocalPlayerProbe.x).
    if (YTMUSingServerTogglePause(isPlaying)) return YES;
    // Drive playback through the player directly: explicit pause/play based
    // on our tracked state beats toggle selectors that may not exist on the
    // current now-playing VC. Player first, now-playing VC as fallback.
    BOOL wantPause = isPlaying;
    YTPlayerViewController *player = g_activePlayer;
    if (player) {
        SEL playPause = wantPause ? @selector(pause) : @selector(play);
        if ([player respondsToSelector:playPause]) {
            YTMUInvokeNoArgs(player, playPause);
            sendDebugLog(wantPause ? @"[MUSIC] landscape pause via player" : @"[MUSIC] landscape play via player");
            return YES;
        }
        if ([player respondsToSelector:@selector(togglePlayPause)]) {
            YTMUInvokeNoArgs(player, @selector(togglePlayPause));
            sendDebugLog(@"[MUSIC] landscape play/pause via player toggle");
            return YES;
        }
    }
    UIViewController *np = g_activeNowPlayingVC;
    if (np && [np respondsToSelector:@selector(didTapPlayPauseButton)]) {
        YTMUInvokeNoArgs(np, @selector(didTapPlayPauseButton));
        sendDebugLog(@"[MUSIC] landscape play/pause via now-playing VC");
        return YES;
    }
    if (np && [np respondsToSelector:@selector(togglePlayPause)]) {
        YTMUInvokeNoArgs(np, @selector(togglePlayPause));
        sendDebugLog(@"[MUSIC] landscape play/pause via now-playing toggle");
        return YES;
    }
    // Fallback: send touch to any play/pause control under now-playing view
    UIView *npView = (np && np.isViewLoaded) ? np.view : nil;
    if (npView) {
        for (UIView *sub in npView.subviews) {
            if (YTMUTryTapPlayPauseIn(sub, 0)) {
                    sendDebugLog(@"[MUSIC] landscape play/pause via now-playing sub-control");
                return YES;
            }
        }
    }
    UIViewController *top = topMostViewController();
    if (top && ![top isKindOfClass:[YTMULyricsViewController class]] && [top respondsToSelector:@selector(didTapPlayPauseButton)]) {
        YTMUInvokeNoArgs(top, @selector(didTapPlayPauseButton));
        sendDebugLog(@"[MUSIC] landscape play/pause via top VC");
        return YES;
    }
    sendDebugLog(@"[MUSIC] landscape play/pause: no handler (nowPlayingVC nil or missing selector)");
    return NO;
}
static void YTMUTransportQueue(void) {
    // No public queue-openance selector is probed here: reuse the
    // now-playing VC's own queue affordance when it answers, else do
    // nothing rather than guessing a nav push that would break playback.
    UIViewController *np = g_activeNowPlayingVC;
    for (NSString *name in @[@"didTapQueueButton", @"showQueue", @"openQueue", @"presentQueue"]) {
        SEL sel = NSSelectorFromString(name);
        if (np && [np respondsToSelector:sel]) { YTMUInvokeNoArgs(np, sel); return; }
    }
    UIViewController *top = topMostViewController();
    for (NSString *name in @[@"didTapQueueButton", @"showQueue", @"openQueue", @"presentQueue"]) {
        SEL sel = NSSelectorFromString(name);
        if (top && [top respondsToSelector:sel]) { YTMUInvokeNoArgs(top, sel); return; }
    }
}
static void YTMUMergedSingCycleMode(void) {
    YTMUVocalSeparationManager *mgr = [YTMUVocalSeparationManager sharedInstance];
    YTMUVocalSeparationMode next = mgr.selectedMode == YTMUVocalSeparationModeNormal
        ? YTMUVocalSeparationModeBackgroundOnly
        : mgr.selectedMode == YTMUVocalSeparationModeBackgroundOnly
        ? YTMUVocalSeparationModeVocalOnly
        : YTMUVocalSeparationModeNormal;
    mgr.selectedMode = next;
    if (next != YTMUVocalSeparationModeNormal) {
        if (YTMUSingServerModeEnabled()) {
            // Deduped + cache-aware inside; state shows on the badge.
            YTMUSingServerPrepare(nil, nil);
        } else {
            // This iPhone: setSelectedMode already tried the render
            // tap; only fall back to prepared audio when no tap
            // could attach to the current item.
            [mgr loadModelIfAvailableWithCompletion:nil];
            if (mgr.hasModelOnDisk && !YTMUSingRenderActive() && !YTMUSingRenderAttachCurrent() && !YTMUSingStreamIsActive())
                YTMUSingStreamSetActive(YES);
        }
    }
    sendDebugLog([NSString stringWithFormat:@"[MUSIC] merged Sing mode=%ld server=%d",
                  (long)next, YTMUSingServerModeEnabled()]);
}
static void YTMURefreshMergedSingButton(UIButton *button, UIView *refView) {
    if (!button) return;
    UIColor *off = YTMULyricInk(0.92, 0.92, refView);
    YTMUVocalSeparationMode mode = [YTMUVocalSeparationManager sharedInstance].selectedMode;
    BOOL instrumental = mode == YTMUVocalSeparationModeBackgroundOnly;
    BOOL vocals = mode == YTMUVocalSeparationModeVocalOnly;
    BOOL stem = instrumental || vocals;
    UIColor *accent = YTMUChromeAccent(0.45, refView);
    UIColor *tint = stem ? accent : off;
    if (![button.tintColor isEqual:tint]) button.tintColor = tint;
    UIColor *bg = stem ? [accent colorWithAlphaComponent:0.18]
                       : [UIColor clearColor];
    if (![button.backgroundColor isEqual:bg]) button.backgroundColor = bg;
    NSString *a11y = instrumental ? @"Sing: Instrumental"
                   : vocals ? @"Sing: Vocals" : @"Sing: Normal";
    if (![button.accessibilityLabel isEqualToString:a11y])
        button.accessibilityLabel = a11y;
    UILabel *badge = [button viewWithTag:kYTMUMergedSingBadgeTag];
    if (badge) {
        YTMUSetHiddenIfChanged(badge, !stem);
        NSString *badgeText = instrumental ? @"伴奏" : vocals ? @"人聲" : nil;
        if (stem && YTMUSingServerModeEnabled()
            && !YTMUSingServerStemsCached(g_currentVideoID)) {
            // Not ready yet: the badge says why instead of pretending
            // the stem is playing. Ready/cached keeps 伴奏/人聲.
            NSString *state = YTMUSingServerState();
            if ([state hasPrefix:@"uploading:"])
                badgeText = [NSString stringWithFormat:@"上傳%@%%", [state substringFromIndex:10]];
            else if ([state hasPrefix:@"processing:"])
                badgeText = [NSString stringWithFormat:@"處理%@%%", [state substringFromIndex:11]];
            else if ([state isEqualToString:@"queued"]) badgeText = @"排隊中";
            else if ([state isEqualToString:@"downloading"]) badgeText = @"下載中";
            else if ([state isEqualToString:@"failed"]) badgeText = @"失敗";
            else if ([state isEqualToString:@"timeout"]) badgeText = @"逾時";
            else if ([state isEqualToString:@"disabled"]) badgeText = @"已關閉";
            else if ([state isEqualToString:@"need_pairing"]) badgeText = @"未配對";
            else if ([state isEqualToString:@"need_song"]) badgeText = @"需下載";
            else if (![state isEqualToString:@"ready"]) badgeText = @"準備中";
            button.accessibilityLabel = [NSString stringWithFormat:@"Sing: %@ (%@)",
                instrumental ? @"Instrumental" : @"Vocals", state];
        } else if (stem && !YTMUSingServerModeEnabled()
                   && ![YTMUVocalSeparationManager sharedInstance].isModelReady) {
            // This iPhone without the model cannot separate yet;
            // say so instead of showing 伴奏/人聲 over dry audio.
            // The download row lives in Sing settings.
            badgeText = @"需模型";
            button.accessibilityLabel = [NSString stringWithFormat:@"Sing: %@ (model needed)",
                instrumental ? @"Instrumental" : @"Vocals"];
        }
        if (![badge.text isEqualToString:badgeText]) badge.text = badgeText;
        if (![badge.textColor isEqual:accent]) badge.textColor = accent;
        if (button.subviews.lastObject != badge)
            [button bringSubviewToFront:badge];
    }
    UIEdgeInsets insets = stem ? UIEdgeInsetsMake(-9, 0, 9, 0)
                               : UIEdgeInsetsZero;
    if (!UIEdgeInsetsEqualToEdgeInsets(button.imageEdgeInsets, insets))
        button.imageEdgeInsets = insets;
    NSString *name = instrumental ? @"mic.slash.fill"
                   : vocals ? @"mic.fill" : @"mic";
    UIImage *img = YTMUTransportGlyph(name, 20)
        ?: (instrumental ? YTMUTransportGlyph(@"mic.slash", 20) : nil)
        ?: YTMUTransportGlyph(@"mic", 20);
    YTMUSetButtonGlyph(button, img,
                       stem ? (badge.text ?: @"Sing") : @"Sing",
                       stem ? accent : off);
}


// ---- Sing mode menu restyle (player page) ----
// The menu itself lives in VocalSeparation.x (YTMUVocalSeparationBar):
// a solid lime-green selected pill (0.66,0.90,0.20) whose panel is
// anchored at the title row and grows down over the seek bar and
// total-time label (build 547 video). The bar is restyled from here:
// song-glass selected pill with white ink, and the expanded panel
// shifted up clear of the seek row. Restyle runs after the bar's own
// refreshSelection/layout, is value-changed-only, and never touches
// the mode logic.
@interface YTMUVocalSeparationBar : UIView
@property (nonatomic, assign, getter=isExpanded) BOOL expanded;
- (void)layoutForPlayerSize:(CGSize)size;
- (void)refreshSelection;
@end
static void YTMURestyleSingMenu(UIView *bar) {
    if (!bar) return;
    UIColor *accent = YTMUChromeAccent(0.30, bar);
    UIColor *selectedFill = YTMUSongGlassFill(0.42);
    UIColor *ink = YTMULyricInk(0.96, 0.96, bar);
    UIColor *dimInk = YTMULyricInk(0.82, 0.82, bar);
    NSMutableArray *stack = [NSMutableArray arrayWithObject:bar];
    while (stack.count) {
        UIView *u = stack.lastObject;
        [stack removeLastObject];
        [stack addObjectsFromArray:u.subviews];
        if ([u isKindOfClass:[UIVisualEffectView class]]) {
            // Panel: keep its blur, song-glass edge instead of the
            // flat white hairline.
            UIColor *border = YTMUSongGlassBorder(0.42);
            if (u.layer.borderWidth != 0.75) u.layer.borderWidth = 0.75;
            if (!CGColorEqualToColor(u.layer.borderColor, border.CGColor))
                u.layer.borderColor = border.CGColor;
            continue;
        }
        if (![u isKindOfClass:[UIButton class]]) continue;
        UIButton *button = (UIButton *)u;
        NSString *title = button.currentTitle;
        BOOL isMode = [title isEqualToString:@"Vocals only"] ||
                      [title isEqualToString:@"Normal"] ||
                      [title isEqualToString:@"Background only"];
        if (!isMode) {
            if (![button.tintColor isEqual:dimInk])
                button.tintColor = dimInk;
            continue;
        }
        // Selected = the bar painted a solid fill behind it (the
        // lime pill). Our own fill is translucent glass, so a
        // near-opaque background is the selection signal each time
        // refreshSelection repaints.
        CGFloat bgAlpha = button.backgroundColor
            ? CGColorGetAlpha(button.backgroundColor.CGColor) : 0;
        BOOL selected = bgAlpha > 0.85;
        UIColor *fill = selected ? selectedFill : [UIColor clearColor];
        if (![button.backgroundColor isEqual:fill])
            button.backgroundColor = fill;
        UIColor *titleInk = selected ? ink : dimInk;
        if (![[button titleColorForState:UIControlStateNormal] isEqual:titleInk])
            [button setTitleColor:titleInk forState:UIControlStateNormal];
        CGFloat borderW = selected ? 0.75 : 0.0;
        if (button.layer.borderWidth != borderW)
            button.layer.borderWidth = borderW;
        if (selected &&
            !CGColorEqualToColor(button.layer.borderColor, accent.CGColor))
            button.layer.borderColor = accent.CGColor;
        if (button.layer.cornerRadius != 13)
            button.layer.cornerRadius = 13;
    }
}
%hook YTMUVocalSeparationBar
- (void)refreshSelection {
    %orig;
    YTMURestyleSingMenu(self);
}
- (void)layoutForPlayerSize:(CGSize)size {
    %orig;
    YTMURestyleSingMenu(self);
    // Expanded panel grows down from the title row, straight over
    // the seek bar / total time. Shift the whole bar up so the
    // panel's bottom clears the seek row; the collapsed mic handle
    // stays at the title row. layoutForPlayerSize resets the frame
    // to y=0 on every pass, so the shift is applied once per pass
    // from that known origin, never accumulated.
    if (self.isExpanded && fabs(self.frame.origin.y) < 0.5) {
        CGRect f = self.frame;
        f.origin.y -= 92.0;
        self.frame = f;
    }
}
%end

static NSString *YTMUCleanVideoTitle(NSString *raw) {
    if (!raw.length) return nil;
    NSString *head = raw;
    NSRange bar = [raw rangeOfString:@"|"];
    if (bar.location != NSNotFound) head = [raw substringToIndex:bar.location];
    head = [head stringByReplacingOccurrencesOfString:@" - Topic" withString:@""];
    NSCharacterSet *brackets = [NSCharacterSet characterSetWithCharactersInString:@"()[]【】「」"];
    NSMutableString *out = [NSMutableString string];
    NSUInteger i = 0;
    while (i < head.length) {
        unichar c = [head characterAtIndex:i];
        if (![brackets characterIsMember:c]) {
            [out appendFormat:@"%C", c];
            i++;
            continue;
        }
        NSUInteger close = i + 1;
        while (close < head.length && ![brackets characterIsMember:[head characterAtIndex:close]]) close++;
        NSString *inner = (close < head.length)
            ? [head substringWithRange:NSMakeRange(i + 1, close - i - 1)] : @"";
        NSString *low = inner.lowercaseString;
        BOOL qualifier = ([low containsString:@"official"] || [low containsString:@"video"] ||
                          [low containsString:@"lyric"] || [low containsString:@"mv"] ||
                          [low containsString:@"歌詞"] || [low containsString:@"歌词"] ||
                          [low containsString:@"audio"] || [low containsString:@"hd"] ||
                          [low containsString:@"hq"] || [low containsString:@"m/v"] ||
                          [low containsString:@"visualizer"]);
        if (!qualifier) [out appendString:inner];  // 【初音ミク】 is part of the name
        i = (close < head.length) ? close + 1 : close;
    }
    NSString *cleaned = [out stringByTrimmingCharactersInSet:
                         [NSCharacterSet characterSetWithCharactersInString:@" -|·"]];
    return cleaned.length ? cleaned : raw;
}
static void YTMUFillFromLocalMediaName(NSString *vid, NSString * __strong *title, NSString * __strong *artist) {
    if (!title || !artist) return;
    if ((*title).length && (*artist).length) return;
    NSString *name = YTMULocalMediaNameForVideoID(vid);
    if (!name.length) return;
    // A download whose response carried no title was saved under the video id;
    // that is an id, not a song name.
    if ([name isEqualToString:vid]) return;
    NSRange split = [name rangeOfString:@" - " options:NSBackwardsSearch];
    if (split.location == NSNotFound) {
        if (!(*title).length) *title = YTMUCleanVideoTitle(name);
        return;
    }
    NSString *author = [name substringToIndex:split.location];
    NSString *song = [name substringFromIndex:NSMaxRange(split)];
    if (!(*title).length && song.length) *title = YTMUCleanVideoTitle(song);
    if (!(*artist).length && author.length) *artist = YTMUCleanVideoTitle(author);
}
static BOOL YTMUHeaderTextIsLyricLine(NSArray *lyrics, NSString *txt) {
    NSString *needle = [txt stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!needle.length) return NO;
    for (id entry in lyrics) {
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        id raw = entry[@"text"];
        if (![raw isKindOfClass:[NSString class]]) continue;
        NSString *line = [raw stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([line isEqualToString:needle]) return YES;
        NSString *shown = YTMUNormalizedLyricText(raw);
        if (shown.length && [shown isEqualToString:needle]) return YES;
    }
    return NO;
}
static void YTMULoadArtworkForVideo(NSString *videoID,
                                    void (^done)(UIImage *img, NSString *videoID)) {
    if (!videoID.length || !done) return;
    NSString *maxURL = [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/maxresdefault.jpg", videoID];
    [[[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:maxURL] completionHandler:^(NSData *data, NSURLResponse *res, NSError *err) {
        NSHTTPURLResponse *httpRes = (NSHTTPURLResponse *)res;
        if (!err && data && httpRes.statusCode == 200) {
            UIImage *img = [UIImage imageWithData:data];
            if (img) {
                dispatch_async(dispatch_get_main_queue(), ^{ done(img, videoID); });
                return;
            }
        }
        NSString *hqURL = [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", videoID];
        [[[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:hqURL] completionHandler:^(NSData *d2, NSURLResponse *r2, NSError *e2) {
            if (!e2 && d2) {
                UIImage *img2 = [UIImage imageWithData:d2];
                if (img2) {
                    dispatch_async(dispatch_get_main_queue(), ^{ done(img2, videoID); });
                }
            }
        }] resume];
    }] resume];
}
// Sample new artwork into the shared mean/bucket; YES when ink must be
// re-resolved (mean moved or bucket flipped).
static BOOL YTMUProbeArtworkBrightness(UIImage *img) {
    CGFloat lum = YTMUArtworkLuminance(img);
    if (lum < 0) return NO;
    UIColor *mean = YTMUArtworkAverageColor(img);
    BOOL meanMoved = (mean != s_ytmuArtworkMean) && ![mean isEqual:s_ytmuArtworkMean];
    YTMUSetArtworkMeanColor(mean);
    int light = 0; // forced dark chrome (see YTMUBgIsLight)
    if (light == g_ytmu_bgLight && !meanMoved) return NO;
    g_ytmu_bgLight = light;
    sendDebugLog([NSString stringWithFormat:@"[MUSIC] bg luminance %.2f -> white ink (forced dark, tint %@)", lum, mean ? @"artwork" : @"none"]);
    return YES;
}
static UIView *YTMUApplySongTint(UIImage *img, UIView *host, UIView *blurView, UIView *tintView) {
    if (!img || !host || !blurView) return tintView;
    UIColor *avg = s_ytmuArtworkMean;
    if (!avg) {
        avg = YTMUArtworkAverageColor(img);
        YTMUSetArtworkMeanColor(avg);
    }
    if (!avg) return tintView;
    if (!tintView) {
        tintView = [[UIView alloc] initWithFrame:host.bounds];
        tintView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        tintView.userInteractionEnabled = NO;
        tintView.backgroundColor = [UIColor clearColor];
        [host insertSubview:tintView aboveSubview:blurView];
    }
    [UIView animateWithDuration:0.6 animations:^{
        tintView.backgroundColor = [avg colorWithAlphaComponent:0.30];
    }];
    return tintView;
}


static BOOL __attribute__((unused)) YTMUIsLandscapeBounds(CGSize size) {
    return size.width > size.height;
}

// Exactly ONE close affordance per configuration. The portrait sheet header
// carries its own "X" (created only for the modal sheet) and the fullscreen
// layout has landscapeExitButton; both were visible at the same time in
// landscape, and the header's menu button also overlapped the exit button at
// the top-right corner. The header close button is therefore found by tag
// (LyricsShared.h owns the ivars and is not edited from here) and the header's
// two buttons are hidden for the whole time the landscape branch runs -- never
// destroyed, the portrait branch shows them again.
static const NSInteger YTMUHeaderCloseTag = 8889;
// The thick drag bar the modal portrait sheet carries (the system grabber is
// 34x5 and nearly invisible on the blurred artwork background; YouTube Music's
// is a wide capsule). Found by tag out of self.view -- LyricsShared.h owns the
// ivars and is not edited from here.
static const NSInteger YTMUGrabberTag = 8890;
static UIView *YTMUGrabberView(UIView *root) {
    if (!root) return nil;
    UIView *found = [root viewWithTag:YTMUGrabberTag];
    return [found isKindOfClass:[UIView class]] ? found : nil;
}
static UIButton *YTMUHeaderCloseButton(UIView *header) {
    if (!header) return nil;
    UIView *found = [header viewWithTag:YTMUHeaderCloseTag];
    return [found isKindOfClass:[UIButton class]] ? (UIButton *)found : nil;
}

// The engagement panel's own chrome. YTEngagementPanelHeaderView (title + the
// panel's dismiss control) is a SIBLING of the content container our view lives
// in, so ytmu_assertOnTop -- which only walks our own superview -- never saw it
// and its X stayed on screen next to ours. Hidden with our siblings while our
// lyrics fill the panel, restored on the way out.
static UIView *YTMUPanelHeaderSibling(UIView *container) {
    UIView *parent = container.superview;
    if (!parent) return nil;
    for (UIView *sub in parent.subviews) {
        if (sub == container) continue;
        if ([NSStringFromClass([sub class]) containsString:@"EngagementPanelHeader"]) return sub;
    }
    return nil;
}

// Fullscreen retranslate button. LyricsShared.h owns the ivars and must not
// be edited from here, so the button is found through the toolbar by tag (the
// same pattern the album-card shadow uses with 7104).
static const NSInteger YTMURetranslateTag = 7105;
static UIButton *YTMURetranslateButton(UIView *toolbar) {
    return (UIButton *)[toolbar viewWithTag:YTMURetranslateTag];
}
// Latched while a retranslate is in flight, so the button cannot re-enter and
// the finishing path runs exactly once (payload landed, failure, watchdog).
static BOOL s_retranslateRunning = NO;

// Per-instance state that LyricsShared.h has no property for. Associated
// objects (not function statics: with a modal sheet AND the embedded panel
// live at once a static is shared by both, which is how the blur style got
// stuck on the first instance that ever resolved one).
//   s_ytmuArtRequestKey  video id whose cover this instance already asked for
//   s_ytmuBlurStyleKey   last blur style this instance applied
//   s_ytmuBlurHaveKey    whether that last style is meaningful
//   s_ytmuClosedByRotationKey  this instance was closed by the rotate-to-
//                              portrait path or by the auto-open switch going
//                              off, and no late payload may un-hide it again
static char s_ytmuArtRequestKey;
static char s_ytmuBlurStyleKey;
static char s_ytmuBlurHaveKey;
static char s_ytmuClosedByRotationKey;

// Same-page morph state. The merged page is ONE surface with two
// layout states: YTMUMergedLyricsView, a plain UIView added directly
// to the watch host view -- no child view controller, no modal.
// Chiu, verbatim: 「背景的部分 而且部件沒有動 只有創一個新的做動畫 要修」
// -- the morph animates the REAL components in place (the merged
// view's own thumb/title/artist/backdrop/chrome/table subviews, and
// the native host chrome's alpha), never a newly created snapshot or
// clone layer animated while the originals sit still or hide. The
// only native views hidden outright are cover/title/artist, and only
// at the swap frames where the merged view's real thumb/title/artist
// already sit exactly on their frames; everything else (native
// overlay/controls/footer, merged backdrop tint/blur) animates
// continuously on one ~0.38s timeline. Reduce motion is instant.
// State lives in an associated object on the surface view itself.
static char s_ytmuMorphKey;
static NSMutableDictionary *YTMUMorphState(id surface, BOOL create) {
    NSMutableDictionary *state = objc_getAssociatedObject(surface, &s_ytmuMorphKey);
    if (!state && create) {
        state = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(surface, &s_ytmuMorphKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}
static void YTMURecordHostChromeForLyrics(UIView *surface, UIView *host) {
    if (!surface || !host) return;
    NSMutableDictionary *state = YTMUMorphState(surface, YES);
    if (state[@"hiddenChrome"]) return;
    // Every native chrome piece that would otherwise stay at full
    // alpha under the semi-transparent morph backdrop and ghost
    // through it: header bar, seek/time control, Sing mic bar and
    // the player volume pill, not just overlay/controls/footer.
    // Title/artist/cover are NOT here: they swap-hide at the frame
    // the merged thumb/title/artist land on their frames.
    NSSet *names = [NSSet setWithObjects:@"YTMVideoOverlayView",
                    @"YTDoubleTapToSeekView", @"YTMPlayerControlsView",
                    @"YTMPlayerHeaderView", @"YTMTimeControl",
                    @"YTMUVocalSeparationBar", nil];
    NSMutableArray *recorded = [NSMutableArray array];
    NSMutableArray *stack = [NSMutableArray arrayWithObject:host];
    NSInteger visits = 0;
    while (stack.count && visits++ < 6000) {
        UIView *u = stack.lastObject; [stack removeLastObject];
        if (u == surface) continue;              // never descend into our page
        BOOL volumePill = NO;
        if (u != host && CGRectGetHeight(u.bounds) > 0 &&
            CGRectGetHeight(u.bounds) <= 50) {
            for (UIView *sv in u.subviews)
                if ([sv isKindOfClass:[MPVolumeView class]]) {
                    volumePill = YES;
                    break;
                }
        }
        if ([names containsObject:NSStringFromClass(u.class)] ||
            u.tag == 7360 || volumePill) {
            [recorded addObject:@{@"view": u, @"hidden": @(u.hidden),
                                   @"alpha": @(u.alpha)}];
            continue;                            // children go with the parent
        }
        [stack addObjectsFromArray:u.subviews];
    }
    state[@"hiddenChrome"] = recorded;
    sendDebugLog([NSString stringWithFormat:@"[MUSIC] lyrics transition: recorded %lu host chrome views",
                  (unsigned long)recorded.count]);
}
// Drive the recorded native chrome to a fraction of its recorded
// alpha. Called inside the morph animation block (open: 1 -> 0,
// close: 0 -> 1) so the real native transport/footer fade in place
// on the same timeline as the merged chrome, instead of vanishing
// in the first frame and reappearing in the last.
static void YTMUSetHostChromeAlphaFraction(id surface, CGFloat fraction) {
    NSMutableDictionary *state = YTMUMorphState(surface, NO);
    for (NSDictionary *entry in state[@"hiddenChrome"]) {
        UIView *u = entry[@"view"];
        if ([entry[@"hidden"] boolValue]) continue;
        u.alpha = [entry[@"alpha"] doubleValue] * fraction;
    }
}
// Open landing: native chrome is fully faded; now hide it outright
// so the player layout cannot resurrect the footer (tag 7360) over
// the merged page between morphs. The tick re-asserts this.
static void YTMUFinishHideHostChromeForLyrics(id surface) {
    NSMutableDictionary *state = YTMUMorphState(surface, NO);
    for (NSDictionary *entry in state[@"hiddenChrome"]) {
        UIView *u = entry[@"view"];
        u.alpha = 0;
        u.hidden = YES;
    }
}
// Close start: unhide native chrome at alpha 0 so the timeline can
// fade the real views back in; detach restores them verbatim.
static void YTMUBeginShowHostChromeForLyrics(id surface) {
    NSMutableDictionary *state = YTMUMorphState(surface, NO);
    for (NSDictionary *entry in state[@"hiddenChrome"]) {
        UIView *u = entry[@"view"];
        if ([entry[@"hidden"] boolValue]) continue;
        // Alpha is left as presented: 0 from the open landing, or
        // the captured mid-fade value on a rapid close. The timeline
        // animates it to the recorded value from there.
        u.hidden = NO;
    }
}
static void YTMURestoreHostChromeForLyrics(id surface) {
    NSMutableDictionary *state = YTMUMorphState(surface, NO);
    NSArray *hidden = state[@"hiddenChrome"];
    for (NSDictionary *entry in hidden) {
        UIView *u = entry[@"view"];
        [u.layer removeAllAnimations];
        u.hidden = [entry[@"hidden"] boolValue];
        u.alpha = [entry[@"alpha"] doubleValue];
    }
    [state removeObjectForKey:@"hiddenChrome"];
}
// Rapid open/close: freeze every animated subview at its PRESENTED
// value and drop the in-flight animations, so the reverse morph
// starts from what is on screen -- no jump to the model value, no
// leftover animation completing into the other state.
static void YTMUCapturePresentationState(UIView *view) {
    if (!view) return;
    CALayer *presentation = view.layer.presentationLayer;
    if (presentation && view.layer.animationKeys.count) {
        CGFloat alpha = presentation.opacity;
        CGRect bounds = presentation.bounds;
        CGPoint center = presentation.position;
        CGAffineTransform transform =
            CATransform3DGetAffineTransform(presentation.transform);
        [view.layer removeAllAnimations];
        view.alpha = alpha;
        view.bounds = bounds;
        view.center = center;
        view.transform = transform;
    }
    for (UIView *sub in view.subviews)
        YTMUCapturePresentationState(sub);
}
static void YTMUCaptureHostChromeAlpha(id surface) {
    NSMutableDictionary *state = YTMUMorphState(surface, NO);
    for (NSDictionary *entry in state[@"hiddenChrome"]) {
        UIView *u = entry[@"view"];
        CALayer *presentation = u.layer.presentationLayer;
        if (presentation && u.layer.animationKeys.count) {
            CGFloat alpha = presentation.opacity;
            [u.layer removeAllAnimations];
            u.alpha = alpha;
        }
    }
}

// ---- Same-page morph helpers ----
// The lyrics page is the player page transformed, not a page swapped
// in, and not a clone animated over still originals: the merged
// view's real thumbView/titleLabel/artistLabel start exactly on the
// native cover/title/artist frames (the native three hide in that
// same swap frame) and travel to the header frames; the real
// backdrop stack (artwork/blur/overlay/tint) ramps its alpha over
// the player's own backdrop, which stays in place underneath; the
// real chrome subviews translate/fade in as the real native chrome
// fades out. Closing runs the exact reverse and the native three
// are restored in the landing frame.
static BOOL YTMUIsMetadataJunkText(NSString *txt);
static char s_ytmuThumbSourceKey;

// Centre-square crop. The fetched artwork is a 16:9 video thumbnail
// (maxresdefault); AspectFill into the square thumbnail cropped the
// cover's sides off (cut cover text, narrow face). The square art sits
// centred in that frame, so cropping to the centre square first makes
// AspectFill exact instead of a second, tighter crop.
static UIImage *YTMUSquareArtImage(UIImage *img) {
    if (!img) return nil;
    // Bake orientation in first: img.size is oriented, img.CGImage is
    // not, and mixing the two spaces crops the wrong rect and then
    // re-rotates it. The result is always orientation-Up, so the
    // travelling thumbView renders identically from frame one.
    if (img.imageOrientation != UIImageOrientationUp) {
        UIGraphicsBeginImageContextWithOptions(img.size, NO, img.scale);
        [img drawInRect:CGRectMake(0, 0, img.size.width, img.size.height)];
        UIImage *upright = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        if (upright) img = upright;
    }
    CGImageRef cg = img.CGImage;
    if (!cg) return img;
    CGFloat pw = (CGFloat)CGImageGetWidth(cg);
    CGFloat ph = (CGFloat)CGImageGetHeight(cg);
    if (pw <= 0 || ph <= 0) return img;
    CGFloat ratio = pw / ph;
    if (ratio > 0.95 && ratio < 1.05) return img;
    CGFloat side = MIN(pw, ph);
    CGRect crop = CGRectMake((pw - side) / 2.0, (ph - side) / 2.0, side, side);
    CGImageRef cropped = CGImageCreateWithImageInRect(cg, crop);
    if (!cropped) return img;
    UIImage *out = [UIImage imageWithCGImage:cropped scale:img.scale
                                 orientation:UIImageOrientationUp];
    CGImageRelease(cropped);
    return out ?: img;
}
// Thumbnail image, cropped once per source image (the associated
// source pointer is the cache key; never called from layout).
static void YTMUSetThumbnailImage(UIImageView *thumb, UIImage *img) {
    if (!thumb || !img) return;
    if (objc_getAssociatedObject(thumb, &s_ytmuThumbSourceKey) == img &&
        thumb.image) return;
    objc_setAssociatedObject(thumb, &s_ytmuThumbSourceKey, img,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    thumb.contentMode = UIViewContentModeScaleAspectFill;
    thumb.image = YTMUSquareArtImage(img);
}
static NSArray<UIView *> *YTMUBackdropViews(UIView *artwork, UIView *blur,
                                           UIView *overlay, UIView *tint) {
    NSMutableArray *views = [NSMutableArray array];
    if (artwork) [views addObject:artwork];
    if (blur) [views addObject:blur];
    if (overlay) [views addObject:overlay];
    if (tint) [views addObject:tint];
    return views;
}
// Hide the native cover/title/artist at the swap frame where the
// merged view's real thumb/title/artist already occupy their exact
// frames; restored verbatim in the close landing frame.
static void YTMUHideNativeViewsForLyrics(id surface, NSArray<UIView *> *views) {
    if (!surface || !views.count) return;
    NSMutableDictionary *state = YTMUMorphState(surface, YES);
    if (state[@"hiddenNative"]) return;
    NSMutableArray *hidden = [NSMutableArray array];
    for (UIView *u in views) {
        if (!u) continue;
        [hidden addObject:@{@"view": u, @"hidden": @(u.hidden), @"alpha": @(u.alpha)}];
        u.hidden = YES;
    }
    state[@"hiddenNative"] = hidden;
}
static void YTMURestoreNativeViewsForLyrics(id surface) {
    NSMutableDictionary *state = YTMUMorphState(surface, NO);
    for (NSDictionary *entry in state[@"hiddenNative"]) {
        UIView *u = entry[@"view"];
        u.hidden = [entry[@"hidden"] boolValue];
        u.alpha = [entry[@"alpha"] doubleValue];
    }
    [state removeObjectForKey:@"hiddenNative"];
}
// The native title/artist labels under the cover: the first two real
// text labels in the band below the cover art. Their frames are the
// shared-element start/end points for the header morph.
static void YTMUFindNativeTitleArtist(UIView *host, UIView *skip,
                                      CGRect coverFrame,
                                      UILabel **outTitle, UILabel **outArtist,
                                      NSArray<UILabel *> **outTitleCopies) {
    if (outTitle) *outTitle = nil;
    if (outArtist) *outArtist = nil;
    if (outTitleCopies) *outTitleCopies = nil;
    if (!host || CGRectIsEmpty(coverFrame)) return;
    CGFloat bandTop = CGRectGetMaxY(coverFrame) - 4;
    CGFloat bandBottom = bandTop + 110;
    NSMutableArray *found = [NSMutableArray array];
    NSMutableArray *stack = [NSMutableArray arrayWithObject:host];
    NSInteger visits = 0;
    while (stack.count && visits++ < 6000) {
        UIView *u = stack.lastObject; [stack removeLastObject];
        if (u == skip) continue;
        if ([u isKindOfClass:[UILabel class]] && !u.hidden && u.alpha > 0.05 &&
            ![u isKindOfClass:[UIButton class]]) {
            UILabel *lbl = (UILabel *)u;
            NSString *txt = [lbl.text stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            CGRect r = [lbl convertRect:lbl.bounds toView:host];
            if (txt.length >= 1 && txt.length <= 100 &&
                !YTMUIsMetadataJunkText(txt) &&
                lbl.font.pointSize >= 14 &&
                r.origin.y >= bandTop && r.origin.y < bandBottom &&
                r.origin.x < CGRectGetWidth(host.bounds) * 0.7 &&
                CGRectGetWidth(r) >= 48 && CGRectGetHeight(r) >= 15) {
                [found addObject:@{@"label": lbl, @"y": @(r.origin.y),
                                   @"size": @(lbl.font.pointSize)}];
            }
        }
        [stack addObjectsFromArray:u.subviews];
    }
    // Title = largest type in the band (a badge or lyric-preview line
    // above the artist can no longer win by y alone); artist = the
    // first distinct label at or below the title, smaller type first.
    [found sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult bySize = [b[@"size"] compare:a[@"size"]];
        if (bySize != NSOrderedSame) return bySize;
        return [a[@"y"] compare:b[@"y"]];
    }];
    NSDictionary *titleEntry = found.firstObject;
    if (outTitle && titleEntry) *outTitle = titleEntry[@"label"];
    if (outTitleCopies && titleEntry) {
        // The native title is a marquee with two label copies; the
        // morph must swap-hide BOTH or the unhidden copy scrolls
        // through the backdrop for the whole transition.
        NSMutableArray<UILabel *> *copies = [NSMutableArray array];
        for (NSDictionary *d in found) {
            UILabel *lbl = d[@"label"];
            if ([lbl.text isEqualToString:((UILabel *)titleEntry[@"label"]).text] &&
                fabs([d[@"size"] doubleValue] -
                     [titleEntry[@"size"] doubleValue]) <= .5 &&
                fabs([d[@"y"] doubleValue] -
                     [titleEntry[@"y"] doubleValue]) <= 6)
                [copies addObject:lbl];
        }
        *outTitleCopies = copies;
    }
    if (outArtist && titleEntry) {
        CGFloat titleY = [titleEntry[@"y"] doubleValue];
        NSDictionary *best = nil;
        for (NSDictionary *d in found) {
            if (d == titleEntry) continue;
            UILabel *lbl = d[@"label"];
            if (outTitle && [lbl.text isEqualToString:(*outTitle).text]) continue;
            if ([d[@"y"] doubleValue] < titleY - 2) continue;
            if (!best || [d[@"y"] doubleValue] < [best[@"y"] doubleValue])
                best = d;
        }
        if (best) *outArtist = best[@"label"];
    }
}
// ---- Merged portrait lyrics: a view, not a view controller ----
// Chiu, verbatim: 「我就是新ui不想要Vc」. The merged page therefore
// owns no controller at all: this UIView is added directly to the
// watch host view, inside the player surface itself, and the open /
// close morph is its own real subviews moving between the
// player-state frames (native cover + title + artist) and the
// lyrics-state frames (header thumbnail + title + artist, table,
// anchored transport/progress/volume/bottom row). Closing runs the
// exact reverse and removes the view. The legacy
// YTMULyricsViewController remains only for the paths that predate
// the merged UI: the modal sheet (lyrics glass off), the embedded
// engagement panel, and landscape fullscreen. Nothing in the merged
// path allocates, hosts, presents or retains it -- data, cell
// rendering, wipe, transport and Sing are the shared functions above,
// fetch is the same SSE stream through YTMUOpenLyricsStream, and
// playback state comes from the same globals/notifications
// (g_activePlayer, g_currentVideoID, g_currentPlaybackTime,
// YTMUSongDidChange, YTMULyricsDidLoad, YTMUSeekToTime).
//
// Provider menu/switcher, retranslate, offset stepper, FPS meter,
// typewriter translation reveal and the taptic toggle live in the
// merged view's utility row (ported 2026-12-27 at Chiu's request),
// plus a Spotify-style like button in the header. Translation,
// romanization, cue wipe,
// word wipe, break dots, duet alignment/marker and tap-to-seek all
// ride the shared configure/tick code and are present.
@interface YTMUMergedLyricsView : UIView <UITableViewDelegate, UITableViewDataSource, YTMULyricsSurface>
@property (nonatomic, strong) NSArray *lyrics;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, assign) BOOL isSynced;
@property (nonatomic, assign) double clockRawTime;
@property (nonatomic, assign) NSTimeInterval clockRawWall;
@property (nonatomic, assign, readonly) BOOL ytmu_isClosing;
- (void)ytmu_openInHost:(UIView *)host
            coverImage:(UIImage *)coverImage
            coverFrame:(CGRect)coverFrame
           nativeTitle:(UILabel *)nativeTitle
          nativeArtist:(UILabel *)nativeArtist
           titleCopies:(NSArray<UILabel *> *)titleCopies
               videoID:(NSString *)videoID;
- (void)ytmu_closeAnimated:(BOOL)animated;
- (void)ytmu_forceDetach;
- (void)ytmu_fetchLyricsForVideo:(NSString *)videoID;
@end

static __weak YTMUMergedLyricsView *g_mergedLyricsView = nil;

@interface YTMUMergedLyricsView ()
@property (nonatomic, strong) UIImageView *artworkImageView;
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIView *darkOverlay;
@property (nonatomic, strong) UIView *songTintView;
@property (nonatomic, strong) UIImageView *thumbView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *artistLabel;
@property (nonatomic, strong) UIButton *closeButton;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) UIView *progressTrack;
@property (nonatomic, strong) UIView *progressFill;
@property (nonatomic, strong) UIView *progressKnob;
@property (nonatomic, strong) UILabel *elapsedLabel;
@property (nonatomic, strong) UILabel *totalLabel;
@property (nonatomic, strong) UIView *seekHitView;
@property (nonatomic, strong) UIButton *prevButton;
@property (nonatomic, strong) UIButton *playButton;
@property (nonatomic, strong) UIButton *nextButton;
@property (nonatomic, strong) MPVolumeView *volumeView;
@property (nonatomic, strong) UIImageView *volumeLowIcon;
@property (nonatomic, strong) UIImageView *volumeHighIcon;
@property (nonatomic, strong) UIButton *lyricButton;
@property (nonatomic, strong) UIButton *queueButton;
@property (nonatomic, strong) UIButton *singButton;
@property (nonatomic, strong) UIButton *likeButton;
@property (nonatomic, assign) BOOL liked;
@property (nonatomic, strong) UIView *utilityGlass;
@property (nonatomic, strong) UIButton *providerPrevButton;
@property (nonatomic, strong) UIButton *providerButton;
@property (nonatomic, strong) UIButton *providerNextButton;
@property (nonatomic, strong) UIButton *retranslateButton;
@property (nonatomic, strong) UIButton *offsetMinusButton;
@property (nonatomic, strong) UIButton *offsetValueButton;
@property (nonatomic, strong) UIButton *offsetPlusButton;
@property (nonatomic, strong) UIButton *tapticButton;
@property (nonatomic, strong) UIButton *moreButton;
@property (nonatomic, strong) UILabel *fpsLabel;
@property (nonatomic, strong) NSArray *providerNames;
@property (nonatomic, assign) NSInteger providerIndex;
@property (nonatomic, copy) NSString *lastProvider;
@property (nonatomic, strong) NSMutableDictionary *typeRows;
@property (nonatomic, assign) NSInteger fpsTicks;
@property (nonatomic, assign) NSTimeInterval fpsWindowStart;
@property (nonatomic, assign) float lastVolume;
@property (nonatomic, strong) UIView *transportGlass;
@property (nonatomic, strong) UIView *closeGlass;
@property (nonatomic, strong) UIView *lyricGlass;
@property (nonatomic, strong) UIView *queueGlass;
@property (nonatomic, strong) UIView *singGlass;
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, assign) NSInteger currentIndex;
@property (nonatomic, strong) NSIndexSet *activeIndexes;
@property (nonatomic, assign) NSInteger lastSungRow;
@property (nonatomic, strong) NSMutableData *timingTable;
@property (nonatomic, assign) NSUInteger timingCount;
@property (nonatomic, assign) BOOL userScrolledLyrics;
@property (nonatomic, assign) CGFloat fittedRowWidth;
@property (nonatomic, assign) BOOL isPlaying;
@property (nonatomic, copy) NSString *videoID;
@property (nonatomic, copy) NSString *artworkVideoID;
@property (nonatomic, copy) NSString *artAskedID;
@property (nonatomic, copy) NSString *lastSongTitle;
@property (nonatomic, copy) NSString *lastSongArtist;
@property (nonatomic, copy) NSString *seedTitle;
@property (nonatomic, copy) NSString *seedArtist;
@property (nonatomic, copy) NSString *statusText;
@property (nonatomic, assign) BOOL isLoading;
@property (nonatomic, strong) id streamClient;
@property (nonatomic, copy) NSString *streamVideoID;
@property (nonatomic, assign) BOOL streamGotLyrics;
@property (nonatomic, assign) BOOL streamFallbackUsed;
@property (nonatomic, strong) NSArray *lastAppliedLyrics;
@property (nonatomic, assign) BOOL closing;
@property (nonatomic, assign) BOOL morphing;
@property (nonatomic, strong) CAGradientLayer *tableFadeMask;
@property (nonatomic, copy) void (^detachBlock)(void);
@property (nonatomic, assign) BOOL opened;
@property (nonatomic, assign) NSInteger tickCount;
@end

@implementation YTMUMergedLyricsView

- (BOOL)ytmu_isClosing { return self.closing; }

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.tag = 9998;   // isLyricsViewVisibleOnScreen's merged tag
    self.lyrics = @[];
    self.currentIndex = -1;
    self.lastSungRow = -1;
    self.isPlaying = YES;
    self.backgroundColor = YTMUBgBaseColor(self);
    self.opaque = YES;

    // Backdrop: blurred artwork + song tint + scrim, same stack and
    // same tokens the controller page used (LyricsLiquidGlassV2 only
    // hooks the controller, so the glass below is built here).
    self.artworkImageView = [[UIImageView alloc] initWithFrame:self.bounds];
    self.artworkImageView.contentMode = UIViewContentModeScaleAspectFill;
    self.artworkImageView.clipsToBounds = YES;
    self.artworkImageView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self addSubview:self.artworkImageView];

    self.blurView = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:YTMUBgBlurStyle(self)]];
    self.blurView.frame = self.bounds;
    self.blurView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self addSubview:self.blurView];

    self.darkOverlay = [[UIView alloc] initWithFrame:self.bounds];
    self.darkOverlay.backgroundColor = YTMUBgOverlayColor(self);
    self.darkOverlay.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.darkOverlay.userInteractionEnabled = NO;
    [self addSubview:self.darkOverlay];
    YTMULGApplyDither(self, self.darkOverlay, .16);

    // Lyrics table.
    self.tableView = [[UITableView alloc] initWithFrame:self.bounds
                                                  style:UITableViewStylePlain];
    self.tableView.clipsToBounds = YES;
    self.tableView.delegate = self;
    self.tableView.dataSource = self;
    self.tableView.backgroundColor = [UIColor clearColor];
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.showsVerticalScrollIndicator = NO;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 85.0;
    self.tableView.contentInsetAdjustmentBehavior =
        UIScrollViewContentInsetAdjustmentNever;
    self.tableView.contentInset = UIEdgeInsetsMake(32, 0, 350, 0);
    // Bottom fade: the table frame ends above the utility pill, so
    // the next line is clipped at that edge; fading the last 28pt
    // keeps a half-cut translation from reading as text drawn under
    // the pill. The mask is the table's own layer, framed in layout
    // only when the table size actually changes.
    self.tableFadeMask = [CAGradientLayer layer];
    self.tableFadeMask.colors = @[
        (id)[UIColor whiteColor].CGColor,
        (id)[UIColor whiteColor].CGColor,
        (id)[UIColor clearColor].CGColor];
    self.tableFadeMask.locations = @[@0.0, @0.94, @1.0];
    self.tableView.layer.mask = self.tableFadeMask;
    [self.tableView registerClass:[YTMULyricsCell class]
           forCellReuseIdentifier:@"YTMULyricsCell"];
    UITapGestureRecognizer *refocus = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(ytmu_endUserScrollLock)];
    refocus.cancelsTouchesInView = NO;
    [self.tableView addGestureRecognizer:refocus];
    [self addSubview:self.tableView];

    self.emptyLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
    self.emptyLabel.userInteractionEnabled = NO;
    self.emptyLabel.hidden = YES;
    [self addSubview:self.emptyLabel];

    // Header: thumbnail + title/artist + close.
    self.thumbView = [[UIImageView alloc] initWithFrame:CGRectZero];
    self.thumbView.contentMode = UIViewContentModeScaleAspectFill;
    self.thumbView.clipsToBounds = YES;
    // Neutral placeholder: the song-glass fill here was a pink square
    // at the header whenever art had not landed yet.
    self.thumbView.backgroundColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.08];
    self.thumbView.layer.cornerRadius = 7;
    self.thumbView.layer.cornerCurve = kCACornerCurveContinuous;
    self.thumbView.layer.masksToBounds = YES;
    self.thumbView.layer.borderWidth = 0.75;
    self.thumbView.layer.borderColor = YTMUSongGlassBorder(0.45).CGColor;
    self.thumbView.userInteractionEnabled = NO;
    [self addSubview:self.thumbView];

    // Header type fits instead of truncating: 20/15pt with shrink-to-
    // fit down to 65% keeps a long title readable in the width the
    // like/close circles leave, where 22pt ellipsised after ~8 CJK
    // glyphs. Anchor at the left edge so the morph can travel the
    // real label by center+bounds+transform with its leading edge
    // tracking the native title's leading edge exactly.
    self.titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
    self.titleLabel.numberOfLines = 1;
    self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.titleLabel.adjustsFontSizeToFitWidth = YES;
    self.titleLabel.minimumScaleFactor = 0.65;
    self.titleLabel.layer.anchorPoint = CGPointMake(0, 0.5);
    [self addSubview:self.titleLabel];

    self.artistLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.artistLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    self.artistLabel.numberOfLines = 1;
    self.artistLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.artistLabel.adjustsFontSizeToFitWidth = YES;
    self.artistLabel.minimumScaleFactor = 0.7;
    self.artistLabel.layer.anchorPoint = CGPointMake(0, 0.5);
    [self addSubview:self.artistLabel];

    self.closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *xCfg = [UIImageSymbolConfiguration
            configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];
        UIImage *xmark = [[UIImage systemImageNamed:@"xmark"]
            imageWithConfiguration:xCfg];
        if (xmark) [self.closeButton setImage:xmark forState:UIControlStateNormal];
    }
    if (!self.closeButton.currentImage) {
        [self.closeButton setTitle:@"X" forState:UIControlStateNormal];
        self.closeButton.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    }
    self.closeButton.accessibilityLabel = @"Close lyrics";
    [self.closeButton addTarget:self action:@selector(ytmu_closeTapped:)
               forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:self.closeButton];

    // Anchored chrome: progress, transport, volume, bottom row.
    self.progressTrack = [[UIView alloc] initWithFrame:CGRectZero];
    self.progressTrack.layer.cornerRadius = kYTMUSeekTrackHeight * 0.5;
    self.progressTrack.layer.cornerCurve = kCACornerCurveContinuous;
    self.progressTrack.layer.masksToBounds = YES;
    self.progressTrack.userInteractionEnabled = NO;
    [self addSubview:self.progressTrack];
    self.progressFill = [[UIView alloc] initWithFrame:CGRectZero];
    self.progressFill.layer.cornerRadius = kYTMUSeekTrackHeight * 0.5;
    self.progressFill.layer.cornerCurve = kCACornerCurveContinuous;
    self.progressFill.layer.masksToBounds = YES;
    [self.progressTrack addSubview:self.progressFill];
    self.progressKnob = [[UIView alloc] initWithFrame:CGRectZero];
    self.progressKnob.layer.cornerRadius = kYTMUSeekKnobSize * 0.5;
    self.progressKnob.layer.borderWidth = 0.75;
    self.progressKnob.layer.borderColor = YTMUSongGlassBorder(0.6).CGColor;
    self.progressKnob.userInteractionEnabled = NO;
    [self addSubview:self.progressKnob];
    self.elapsedLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.elapsedLabel.font =
        [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.elapsedLabel.text = @"0:00";
    [self addSubview:self.elapsedLabel];
    self.totalLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.totalLabel.font =
        [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.totalLabel.textAlignment = NSTextAlignmentRight;
    self.totalLabel.text = @"0:00";
    [self addSubview:self.totalLabel];
    // Scrub hit area over the seek bar (the track itself is 5pt).
    self.seekHitView = [[UIView alloc] initWithFrame:CGRectZero];
    self.seekHitView.backgroundColor = [UIColor clearColor];
    UITapGestureRecognizer *seekTap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(ytmu_seekGesture:)];
    [self.seekHitView addGestureRecognizer:seekTap];
    UIPanGestureRecognizer *seekPan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(ytmu_seekGesture:)];
    [self.seekHitView addGestureRecognizer:seekPan];
    [self addSubview:self.seekHitView];

    self.prevButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.prevButton.accessibilityLabel = @"Previous track";
    [self.prevButton addTarget:self action:@selector(ytmu_prevTapped:)
              forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:self.prevButton];
    self.playButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.playButton.accessibilityLabel = @"Play or pause";
    [self.playButton addTarget:self action:@selector(ytmu_playPauseTapped:)
              forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:self.playButton];
    self.nextButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.nextButton.accessibilityLabel = @"Next track";
    [self.nextButton addTarget:self action:@selector(ytmu_nextTapped:)
              forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:self.nextButton];

    self.volumeView = [[MPVolumeView alloc] initWithFrame:CGRectZero];
    self.volumeView.showsVolumeSlider = YES;
    self.volumeView.showsRouteButton = NO;
    [self addSubview:self.volumeView];
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *loCfg = [UIImageSymbolConfiguration
            configurationWithPointSize:18 weight:UIImageSymbolWeightMedium];
        UIImageSymbolConfiguration *hiCfg = [UIImageSymbolConfiguration
            configurationWithPointSize:20 weight:UIImageSymbolWeightMedium];
        self.volumeLowIcon = [[UIImageView alloc] initWithImage:
            [[UIImage systemImageNamed:@"speaker.fill"] imageWithConfiguration:loCfg]];
        self.volumeHighIcon = [[UIImageView alloc] initWithImage:
            [[UIImage systemImageNamed:@"speaker.wave.3.fill"] imageWithConfiguration:hiCfg]];
        for (UIImageView *icon in @[self.volumeLowIcon, self.volumeHighIcon]) {
            icon.contentMode = UIViewContentModeCenter;
            icon.userInteractionEnabled = NO;
            [self addSubview:icon];
        }
    }

    self.lyricButton = [self ytmu_bottomButtonWithImage:@"quote.bubble"
                                               fallback:@"♪"
                                                  label:@"Lyrics"
                                                 action:@selector(ytmu_closeTapped:)
                                              pointSize:20];
    self.queueButton = [self ytmu_bottomButtonWithImage:@"list.bullet"
                                               fallback:@"≡"
                                                  label:@"Up next"
                                                 action:@selector(ytmu_queueTapped:)
                                              pointSize:20];
    // Sing, centre of the bottom row, always visible; processing
    // (This iPhone / Server) is chosen in Sing settings.
    self.singButton = [self ytmu_bottomButtonWithImage:@"mic"
                                              fallback:@"Sing"
                                                 label:@"Sing: Normal"
                                                action:@selector(ytmu_singTapped:)
                                              pointSize:20];
    UILabel *singBadge = [[UILabel alloc] initWithFrame:CGRectMake(0, 31, 44, 11)];
    singBadge.tag = kYTMUMergedSingBadgeTag;
    singBadge.font = [UIFont systemFontOfSize:9 weight:UIFontWeightSemibold];
    singBadge.textAlignment = NSTextAlignmentCenter;
    singBadge.userInteractionEnabled = NO;
    singBadge.hidden = YES;
    [self.singButton addSubview:singBadge];

    // Like, Spotify header style: plus-in-circle, check when liked.
    // Toggle forwards to the native ELM like chip when reachable;
    // per-video persisted state is the optimistic display/fallback.
    self.likeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.likeButton.accessibilityLabel = @"Like";
    [self.likeButton addTarget:self action:@selector(ytmu_likeTapped:)
              forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:self.likeButton];

    // Utility row: provider switcher, retranslate, offset stepper,
    // taptic toggle -- the controller page's toolbar, merged-shaped.
    self.providerPrevButton = [self ytmu_bottomButtonWithImage:@"chevron.left"
        fallback:@"<" label:@"Previous lyric provider"
        action:@selector(ytmu_providerStepTapped:) pointSize:14];
    self.providerPrevButton.tag = -1;
    self.providerButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.providerButton.titleLabel.font =
        [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    self.providerButton.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    // No placeholder word: the section stays hidden until a real
    // source name arrives (see ytmu_refreshProviderLabel).
    [self.providerButton setTitle:@"" forState:UIControlStateNormal];
    self.providerButton.hidden = YES;
    self.providerPrevButton.hidden = YES;
    self.providerButton.accessibilityLabel = @"Lyric providers";
    [self.providerButton addTarget:self action:@selector(ytmu_providerMenuTapped:)
                  forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:self.providerButton];
    self.providerNextButton = [self ytmu_bottomButtonWithImage:@"chevron.right"
        fallback:@">" label:@"Next lyric provider"
        action:@selector(ytmu_providerStepTapped:) pointSize:14];
    self.providerNextButton.hidden = YES;
    self.providerNextButton.tag = 1;
    self.retranslateButton = [self ytmu_bottomButtonWithImage:@"globe"
        fallback:@"T" label:@"Retranslate lyrics"
        action:@selector(ytmu_retranslateTapped:) pointSize:16];
    self.offsetMinusButton = [self ytmu_bottomButtonWithImage:@"minus"
        fallback:@"-" label:@"Lyrics earlier"
        action:@selector(ytmu_offsetStepTapped:) pointSize:16];
    self.offsetMinusButton.tag = -1;
    self.offsetValueButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.offsetValueButton.titleLabel.font =
        [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.offsetValueButton.accessibilityLabel = @"Lyrics offset, long press to reset";
    [self.offsetValueButton addTarget:self action:@selector(ytmu_offsetValueTapped:)
                     forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *offsetReset =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self
            action:@selector(ytmu_offsetResetLongPress:)];
    [self.offsetValueButton addGestureRecognizer:offsetReset];
    [self addSubview:self.offsetValueButton];
    self.offsetPlusButton = [self ytmu_bottomButtonWithImage:@"plus"
        fallback:@"+" label:@"Lyrics later"
        action:@selector(ytmu_offsetStepTapped:) pointSize:16];
    self.offsetPlusButton.tag = 1;
    self.tapticButton = [self ytmu_bottomButtonWithImage:@"waveform"
        fallback:@"~" label:@"Taptic speaker"
        action:@selector(ytmu_tapticTapped:) pointSize:16];
    // Infrequent controls (provider, retranslate, delay) live behind
    // the ••• menu now (Chiu 2026-12-30): the utility pill keeps only
    // the taptic toggle and this button. The old buttons stay alive
    // hidden -- their handlers/state are reused by the menu actions.
    self.moreButton = [self ytmu_bottomButtonWithImage:@"ellipsis"
        fallback:@"•••" label:@"More lyric options"
        action:@selector(ytmu_moreMenuTapped:) pointSize:16];
    for (UIButton *b in @[self.providerPrevButton, self.providerButton,
                          self.providerNextButton, self.retranslateButton,
                          self.offsetMinusButton, self.offsetValueButton,
                          self.offsetPlusButton])
        b.hidden = YES;

    self.fpsLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.fpsLabel.font =
        [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.fpsLabel.hidden = YES;
    self.fpsLabel.userInteractionEnabled = NO;
    [self addSubview:self.fpsLabel];
    self.lastVolume = -1;
    self.providerIndex = -1;
    self.typeRows = [NSMutableDictionary dictionary];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(ytmu_volumeChanged:)
            name:@"AVSystemController_SystemVolumeDidChangeNotification"
          object:nil];

    // Glass containers behind the bare glyphs (song glass tokens;
    // LyricsLiquidGlassV2 framed these for the controller page).
    self.transportGlass = [self ytmu_glassBackdrop];
    self.closeGlass = [self ytmu_glassBackdrop];
    self.lyricGlass = [self ytmu_glassBackdrop];
    self.queueGlass = [self ytmu_glassBackdrop];
    self.singGlass = [self ytmu_glassBackdrop];
    self.utilityGlass = [self ytmu_glassBackdrop];

    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(ytmu_songDidChange:) name:@"YTMUSongDidChange" object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(ytmu_lyricsDidLoad:) name:@"YTMULyricsDidLoad" object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(ytmu_defaultsChanged:)
            name:NSUserDefaultsDidChangeNotification object:nil];

    self.displayLink = [CADisplayLink displayLinkWithTarget:self
                                                   selector:@selector(ytmu_tick)];
    if (@available(iOS 15.0, *)) {
        NSInteger rate = YTMUAnimFrameRate();
        self.displayLink.preferredFrameRateRange = CAFrameRateRangeMake(60, rate, rate);
    } else if ([self.displayLink respondsToSelector:@selector(setPreferredFramesPerSecond:)]) {
        self.displayLink.preferredFramesPerSecond = 120;
    }
    [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop]
                           forMode:NSRunLoopCommonModes];
    [self ytmu_refreshInk];
    YTMUSetTransportIcons(self.prevButton, self.nextButton, self.playButton,
                          self.isPlaying, self);
    YTMURefreshMergedSingButton(self.singButton, self);
    return self;
}

- (UIButton *)ytmu_bottomButtonWithImage:(NSString *)imageName
                                fallback:(NSString *)fallback
                                   label:(NSString *)label
                                  action:(SEL)action
                               pointSize:(CGFloat)pointSize {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImage *img = YTMUTransportGlyph(imageName, pointSize);
    if (img) [b setImage:img forState:UIControlStateNormal];
    if (!b.currentImage) [b setTitle:fallback forState:UIControlStateNormal];
    b.accessibilityLabel = label;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:b];
    return b;
}

- (UIView *)ytmu_glassBackdrop {
    UIView *glass = [[UIView alloc] initWithFrame:CGRectZero];
    glass.userInteractionEnabled = NO;
    glass.layer.cornerCurve = kCACornerCurveContinuous;
    glass.layer.borderWidth = 0.75;
    glass.layer.shadowColor = [UIColor blackColor].CGColor;
    glass.layer.shadowOpacity = 0.22;
    glass.layer.shadowRadius = 12;
    glass.layer.shadowOffset = CGSizeMake(0, 4);
    glass.backgroundColor = YTMUSongGlassFill(0.28);
    glass.layer.borderColor = YTMUSongGlassBorder(0.38).CGColor;
    // Above the backdrop stack, below every control: index 0 put
    // the glass UNDER the opaque artwork/blur/overlay, so no pill
    // or capsule ever rendered (utility row floated bare).
    if (self.darkOverlay)
        [self insertSubview:glass aboveSubview:self.darkOverlay];
    else
        [self addSubview:glass];
    return glass;
}

- (void)dealloc {
    [self.displayLink invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    YTMUCancelLyricsStream(self.streamClient);
}

- (NSArray<UIView *> *)ytmu_backdropViews {
    return YTMUBackdropViews(self.artworkImageView, self.blurView,
                             self.darkOverlay, self.songTintView);
}
// The layers that actually ramp during the morph. Artwork+blur stay
// at alpha 1 for the whole transition: ramping all four together
// meant at alpha .5 the sharp cover showed through a half-strength
// blur -- the recognisable giant face flashing over the player
// backdrop at ~2.0-2.2s and on close. Blurred artwork over the
// player's own blurred field is a near-identical composite, so it
// can swap instantly; only the scrim/tint crossfade.
- (NSArray<UIView *> *)ytmu_backdropRampViews {
    NSMutableArray *views = [NSMutableArray array];
    if (self.darkOverlay) [views addObject:self.darkOverlay];
    if (self.songTintView) [views addObject:self.songTintView];
    return views;
}

- (void)ytmu_refreshInk {
    UIColor *ink = YTMULyricInk(0.97, 0.97, self);
    self.titleLabel.textColor = YTMULyricInk(1.0, 1.0, self);
    self.artistLabel.textColor = YTMULyricInk(0.74, 0.74, self);
    self.emptyLabel.textColor = YTMULyricInk(0.75, 0.75, self);
    for (UIButton *b in @[self.closeButton, self.lyricButton,
                          self.queueButton, self.providerPrevButton,
                          self.providerButton, self.providerNextButton,
                          self.retranslateButton, self.offsetMinusButton,
                          self.offsetValueButton, self.offsetPlusButton,
                          self.tapticButton, self.moreButton]) {
        if (![b.tintColor isEqual:ink]) b.tintColor = ink;
        if (![[b titleColorForState:UIControlStateNormal] isEqual:ink])
            [b setTitleColor:ink forState:UIControlStateNormal];
    }
    // Transport ink is owned by YTMUSetTransportIcons (full white);
    // refreshInk must not dim it back to grey.
    UIColor *volTint = [YTMULyricInk(1.0, 1.0, self) colorWithAlphaComponent:0.88];
    if (![self.volumeLowIcon.tintColor isEqual:volTint])
        self.volumeLowIcon.tintColor = volTint;
    if (![self.volumeHighIcon.tintColor isEqual:volTint])
        self.volumeHighIcon.tintColor = volTint;
    YTMUApplySeekColors(self.progressTrack, self.progressFill, self.progressKnob,
                        self.elapsedLabel, self.totalLabel, self);
    YTMUSetPlayButtonPlaying(self.playButton, self.isPlaying, self);
    YTMURefreshMergedSingButton(self.singButton, self);
    self.fpsLabel.textColor = YTMULyricInk(0.7, 0.75, self);
    [self ytmu_refreshLikeButton];
    [self ytmu_refreshTapticButton];
    [self ytmu_refreshOffsetLabel];
    [self ytmu_refreshProviderLabel];
    for (UIView *glass in @[self.transportGlass, self.closeGlass, self.lyricGlass,
                            self.queueGlass, self.singGlass, self.utilityGlass]) {
        UIColor *fill = YTMUSongGlassFill(0.20);
        if (![glass.backgroundColor isEqual:fill])
            glass.backgroundColor = fill;
        CGColorRef border = YTMUSongGlassBorder(0.32).CGColor;
        if (!CGColorEqualToColor(glass.layer.borderColor, border))
            glass.layer.borderColor = border;
    }
    CGColorRef thumbBorder = [YTMULyricInk(0.30, 0.30, self) CGColor];
    if (!CGColorEqualToColor(self.thumbView.layer.borderColor, thumbBorder))
        self.thumbView.layer.borderColor = thumbBorder;
    CGColorRef knobBorder = [YTMULyricInk(0.55, 0.55, self) CGColor];
    if (!CGColorEqualToColor(self.progressKnob.layer.borderColor, knobBorder))
        self.progressKnob.layer.borderColor = knobBorder;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat W = CGRectGetWidth(self.bounds);
    CGFloat H = CGRectGetHeight(self.bounds);
    if (W <= 0 || H <= 0) return;
    // Landscape belongs to the legacy fullscreen controller. Rotating
    // with the merged page up closes the view (instantly -- the morph
    // frames are portrait geometry) and hands over to that path,
    // whose own auto-open pref still decides.
    if (W > H && self.opened && !self.closing && self.window) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.closing) return;
            [self ytmu_closeAnimated:NO];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                openLyricsFullscreenForLandscape();
            });
        });
        return;
    }
    // Mid-morph the real subviews are being animated between layout
    // states; a layout pass here would reset their frames to the
    // final state and jump the presentation. Final frames were
    // computed before the morph started; landing re-runs layout.
    if (self.morphing) return;
    CGFloat safeTop = 0, safeBottom = 0;
    if (@available(iOS 11.0, *)) {
        safeTop = self.safeAreaInsets.top;
        safeBottom = self.safeAreaInsets.bottom;
        if (self.window) {
            CGRect inWindow = [self convertRect:self.bounds toView:nil];
            CGFloat windowSafeTop = self.window.safeAreaInsets.top -
                                    CGRectGetMinY(inWindow);
            if (windowSafeTop > safeTop) safeTop = windowSafeTop;
            if (safeBottom == 0) safeBottom = self.window.safeAreaInsets.bottom;
        }
    }
    for (UIView *v in [self ytmu_backdropViews])
        YTMUSetFrameIfChanged(v, self.bounds);
    if (!UIAccessibilityIsReduceMotionEnabled() &&
        ![self.artworkImageView.layer animationForKey:@"ytmuLyricsDrift"]) {
        CABasicAnimation *drift =
            [CABasicAnimation animationWithKeyPath:@"transform.scale"];
        drift.fromValue = @1.0;
        drift.toValue = @1.07;
        drift.duration = 26;
        drift.autoreverses = YES;
        drift.repeatCount = HUGE_VALF;
        drift.timingFunction = [CAMediaTimingFunction
            functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [self.artworkImageView.layer addAnimation:drift
                                           forKey:@"ytmuLyricsDrift"];
    }
    // No imageView writes in layout: the thumbnail image is set on
    // open and on artwork arrival, never here.

    // Merged portrait geometry: 28 side margin, 72 thumb radius 7,
    // 14 gap, title 20/artist 15 shrink-to-fit, like + close 40pt
    // buttons (32pt glass circle) at right -- proportionate to the
    // thumbnail, where the old 44pt buttons + 29pt like glyph
    // rivalled it and starved the title into an ellipsis.
    CGFloat margin = 28;
    CGFloat coverS = 72;
    CGFloat coverY = safeTop + 10;
    YTMUSetFrameIfChanged(self.thumbView,
                          CGRectMake(margin, coverY, coverS, coverS));
    CGFloat infoX = margin + coverS + 14;
    CGFloat infoY = coverY + 8;
    CGFloat headerBtn = 36, headerGap = 4;
    CGFloat titleW = MAX(0., W - infoX - margin - headerBtn * 2 - headerGap);
    YTMUSetFrameIfChanged(self.titleLabel,
                          CGRectMake(infoX, infoY, titleW, 26));
    YTMUSetFrameIfChanged(self.artistLabel,
                          CGRectMake(infoX, infoY + 28, titleW, 20));
    YTMUSetFrameIfChanged(self.closeButton,
        CGRectMake(W - margin - headerBtn, coverY + 16, headerBtn, headerBtn));
    YTMUSetFrameIfChanged(self.likeButton,
        CGRectMake(W - margin - headerBtn * 2 - headerGap, coverY + 16,
                   headerBtn, headerBtn));
    YTMUSetFrameIfChanged(self.fpsLabel,
                          CGRectMake(margin, coverY + coverS + 4, 140, 20));
    if (!self.fpsLabel.hidden && self.subviews.lastObject != self.fpsLabel)
        [self bringSubviewToFront:self.fpsLabel];

    CGFloat iconS = 48, playD = 48, tGap = 44;
    CGFloat transH = playD;
    CGFloat volH = 26;
    CGFloat bottomRowH = 44;
    CGFloat needBottom = transH + 18 + volH + 12 + bottomRowH + 20;
    CGFloat transY = MAX(coverY + coverS + 44, H - safeBottom - needBottom);
    CGFloat totalBtnW = iconS + playD + iconS + tGap * 2;
    CGFloat btnX0 = floor((W - totalBtnW) / 2.0);
    YTMUSetFrameIfChanged(self.prevButton,
                          CGRectMake(btnX0, transY, iconS, iconS));
    YTMUSetFrameIfChanged(self.playButton,
                          CGRectMake(btnX0 + iconS + tGap, transY, playD, playD));
    YTMUSetFrameIfChanged(self.nextButton,
        CGRectMake(btnX0 + iconS + tGap + playD + tGap, transY, iconS, iconS));

    CGFloat trackW = W - margin * 2;
    // 8pt lower than the old transY-34: the merged seek sat ~15pt
    // above the native seek, so the bar visibly jumped up on open
    // and down on close. Times end right at the transport top.
    CGFloat trackY = transY - 26;
    CGFloat timesY = trackY + 10;
    // Elapsed left edge = track start, total right edge = track end.
    YTMUSetFrameIfChanged(self.elapsedLabel,
                          CGRectMake(margin, timesY, 64, 16));
    YTMUSetFrameIfChanged(self.totalLabel,
                          CGRectMake(W - margin - 64, timesY, 64, 16));
    // Utility pill above the seek bar: compact, right-aligned, only
    // the frequent taptic toggle + the ••• menu (provider/retranslate/
    // delay moved into the menu 2026-12-30).
    CGFloat utilH = 34, utilY = trackY - utilH - 14;
    CGFloat uBtn = 36, uGap = 4;
    CGFloat utilW = uBtn * 2 + uGap + 12;
    CGFloat ux = W - margin - utilW + 6;
    YTMUSetFrameIfChanged(self.tapticButton,
                          CGRectMake(ux, utilY, uBtn, utilH)); ux += uBtn + uGap;
    YTMUSetFrameIfChanged(self.moreButton,
                          CGRectMake(ux, utilY, uBtn, utilH));
    [self ytmu_frameGlass:self.utilityGlass
                    frame:CGRectMake(W - margin - utilW, utilY, utilW, utilH)
                    below:self.tapticButton];
    YTMUSetFrameIfChanged(self.progressTrack,
        CGRectMake(margin, trackY, trackW, kYTMUSeekTrackHeight));
    YTMUSetFrameIfChanged(self.seekHitView,
                          CGRectMake(margin, trackY - 14, trackW, 32));
    YTMUUpdateProgressViews(self.progressTrack, self.progressFill,
                            self.progressKnob, self.elapsedLabel, self.totalLabel);

    CGFloat volY = transY + transH + 18;
    CGFloat volIconS = 28, volIconGap = 4;
    YTMUSetFrameIfChanged(self.volumeView,
        CGRectMake(margin + volIconS + volIconGap, volY,
                   trackW - (volIconS + volIconGap) * 2, volH));
    YTMUSetFrameIfChanged(self.volumeLowIcon,
        CGRectMake(margin, volY + (volH - volIconS) / 2.0, volIconS, volIconS));
    YTMUSetFrameIfChanged(self.volumeHighIcon,
        CGRectMake(W - margin - volIconS, volY + (volH - volIconS) / 2.0,
                   volIconS, volIconS));
    for (UIView *sv in self.volumeView.subviews) {
        if ([sv isKindOfClass:[UISlider class]])
            YTMUStyleMergedVolumeSlider((UISlider *)sv, self);
    }

    CGFloat botY = volY + volH + 12;
    CGFloat botScale = W / 428.0;
    YTMUSetFrameIfChanged(self.lyricButton,
        CGRectMake(87 * botScale - bottomRowH / 2.0, botY,
                   bottomRowH, bottomRowH));
    YTMUSetFrameIfChanged(self.queueButton,
        CGRectMake(341 * botScale - bottomRowH / 2.0, botY,
                   bottomRowH, bottomRowH));
    YTMUSetHiddenIfChanged(self.singButton, NO);
    YTMUSetFrameIfChanged(self.singButton,
        CGRectMake((W - bottomRowH) / 2.0, botY, bottomRowH, bottomRowH));
    UILabel *singBadge = [self.singButton viewWithTag:kYTMUMergedSingBadgeTag];
    if (singBadge)
        YTMUSetFrameIfChanged(singBadge,
                              CGRectMake(0, bottomRowH - 13, bottomRowH, 11));

    // Glass behind the bare glyphs, framed from the controls.
    CGRect trio = CGRectUnion(self.prevButton.frame, self.nextButton.frame);
    trio = CGRectUnion(trio, self.playButton.frame);
    [self ytmu_frameGlass:self.transportGlass frame:CGRectInset(trio, -14, -6)
                    below:self.prevButton];
    [self ytmu_frameGlass:self.closeGlass
                    frame:CGRectInset(self.closeButton.frame, 4, 4)
                    below:self.closeButton];
    [self ytmu_frameGlass:self.lyricGlass
                    frame:CGRectInset(self.lyricButton.frame, 3, 3)
                    below:self.lyricButton];
    [self ytmu_frameGlass:self.queueGlass
                    frame:CGRectInset(self.queueButton.frame, 3, 3)
                    below:self.queueButton];
    YTMUSetHiddenIfChanged(self.singGlass, self.singButton.hidden);
    [self ytmu_frameGlass:self.singGlass
                    frame:CGRectInset(self.singButton.frame, 3, 3)
                    below:self.singButton];

    // Table: frame ends above the utility pill (no lyric ever draws
    // under the chrome stack), and the bottom contentInset clears
    // the whole stack -- pill + seek + transport + volume + bottom
    // row -- so the last lines can scroll fully clear of it.
    CGFloat tableTop = coverY + coverS + 16;
    CGFloat tableH = MAX(0., (utilY - 10) - tableTop);
    YTMUSetFrameIfChanged(self.tableView,
                          CGRectMake(0, tableTop, W, tableH));
    // The table frame already ends above the utility pill, so the
    // bottom inset only needs tail room for the last lines; the
    // old full-chrome-height inset let the list overscroll a whole
    // chrome stack past its end into blank backdrop.
    UIEdgeInsets insets = UIEdgeInsetsMake(32, 0, 48, 0);
    if (!UIEdgeInsetsEqualToEdgeInsets(self.tableView.contentInset, insets)) {
        self.tableView.contentInset = insets;
        self.tableView.scrollIndicatorInsets = insets;
    }
    if (!CGRectEqualToRect(self.tableFadeMask.frame, self.tableView.bounds))
        self.tableFadeMask.frame = self.tableView.bounds;
    YTMUSetFrameIfChanged(self.emptyLabel,
                          CGRectMake(margin, tableTop, trackW, tableH));
    [self ytmu_updateEmptyState];
    [self ytmu_refitFontSize];
}

- (void)ytmu_frameGlass:(UIView *)glass frame:(CGRect)frame below:(UIView *)below {
    YTMUSetFrameIfChanged(glass, frame);
    CGFloat radius = MIN(CGRectGetWidth(frame), CGRectGetHeight(frame)) * 0.5;
    if (fabs(glass.layer.cornerRadius - radius) > 0.5)
        glass.layer.cornerRadius = radius;
    // Reorder only when actually wrong: an unconditional insert in
    // layout dirty-marks the host and re-enters layout (watchdog).
    if (below && glass.superview == self) {
        NSUInteger glassIndex = [self.subviews indexOfObject:glass];
        NSUInteger belowIndex = [self.subviews indexOfObject:below];
        NSUInteger backdropIndex =
            [self.subviews indexOfObject:self.darkOverlay];
        if (glassIndex != NSNotFound && belowIndex != NSNotFound &&
            glassIndex > belowIndex)
            [self insertSubview:glass belowSubview:below];
        else if (glassIndex != NSNotFound &&
                 backdropIndex != NSNotFound &&
                 glassIndex < backdropIndex)
            [self insertSubview:glass aboveSubview:self.darkOverlay];
    }
}

- (void)ytmu_updateEmptyState {
    NSString *shown = nil;
    if (self.lyrics.count == 0) {
        if ([self.statusText isEqualToString:@"Waiting..."] ||
            [self.statusText isEqualToString:@"Loading..."])
            shown = @"Loading...";
        else if (self.statusText.length)
            shown = [self.statusText stringByReplacingOccurrencesOfString:@"[WARN] "
                                                                withString:@""];
        else if (self.isLoading)
            shown = @"Loading...";
    }
    YTMUSetHiddenIfChanged(self.emptyLabel, shown.length == 0);
    if (![self.emptyLabel.text isEqualToString:shown])
        self.emptyLabel.text = shown;
    if (!self.emptyLabel.hidden &&
        self.subviews.lastObject != self.emptyLabel)
        [self bringSubviewToFront:self.emptyLabel];
}

#pragma mark - Open / close morph

// Anchored chrome that moves/fades as one during the morph: the
// merged view's real subviews, translated down toward the player
// chrome's positions and faded, on the same timeline as the native
// chrome fading out -- a crossfade in place, not a swap.
- (NSArray<UIView *> *)ytmu_chromeViews {
    NSMutableArray *views = [NSMutableArray array];
    for (UIView *v in @[self.closeButton, self.likeButton,
                        self.progressTrack, self.progressKnob,
                        self.elapsedLabel, self.totalLabel,
                        self.prevButton, self.playButton, self.nextButton,
                        self.volumeView, self.lyricButton, self.queueButton,
                        self.singButton, self.providerPrevButton,
                        self.providerButton, self.providerNextButton,
                        self.retranslateButton, self.offsetMinusButton,
                        self.offsetValueButton, self.offsetPlusButton,
                        self.tapticButton, self.moreButton, self.transportGlass,
                        self.closeGlass, self.lyricGlass, self.queueGlass,
                        self.singGlass, self.utilityGlass, self.fpsLabel]) {
        if (v) [views addObject:v];
    }
    if (self.volumeLowIcon) [views addObject:self.volumeLowIcon];
    if (self.volumeHighIcon) [views addObject:self.volumeHighIcon];
    return views;
}

// Place a real header label on a native frame: bounds wide enough
// for the full native text at the label's own font, scaled so the
// rendered size matches the native label, leading edge anchored.
// Animating bounds+center+transform to the header frame then
// travels the actual label with the cover and only ellipsises as
// it lands -- the old clone was born truncated at final width.
- (void)ytmu_placeLabel:(UILabel *)label
          onNativeFrame:(CGRect)nativeFrame
                  scale:(CGFloat)scale {
    scale = MIN(1.8, MAX(0.6, scale ?: 1));
    label.bounds = CGRectMake(0, 0,
                              CGRectGetWidth(nativeFrame) / scale,
                              CGRectGetHeight(nativeFrame) / scale);
    label.center = CGPointMake(CGRectGetMinX(nativeFrame),
                               CGRectGetMidY(nativeFrame));
    label.transform = CGAffineTransformMakeScale(scale, scale);
    label.alpha = 1;
}
- (void)ytmu_placeLabel:(UILabel *)label onFinalFrame:(CGRect)finalFrame {
    label.bounds = CGRectMake(0, 0, CGRectGetWidth(finalFrame),
                              CGRectGetHeight(finalFrame));
    label.center = CGPointMake(CGRectGetMinX(finalFrame),
                               CGRectGetMidY(finalFrame));
    label.transform = CGAffineTransformIdentity;
    label.alpha = 1;
}

- (void)ytmu_openInHost:(UIView *)host
            coverImage:(UIImage *)coverImage
            coverFrame:(CGRect)coverFrame
           nativeTitle:(UILabel *)nativeTitle
          nativeArtist:(UILabel *)nativeArtist
           titleCopies:(NSArray<UILabel *> *)titleCopies
               videoID:(NSString *)videoID {
    self.frame = host.bounds;
    self.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    // Badge text is never a seed: a finder mistake must not become
    // the header or the close-morph target text.
    self.seedTitle = YTMUIsMetadataJunkText(nativeTitle.text)
        ? nil : nativeTitle.text;
    self.seedArtist = YTMUIsMetadataJunkText(nativeArtist.text)
        ? nil : nativeArtist.text;
    if (coverImage) {
        self.artworkImageView.image = coverImage;
        YTMUSetThumbnailImage(self.thumbView, coverImage);
    }
    [self ytmu_updateMetadata];
    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    NSMutableDictionary *state = YTMUMorphState(self, YES);
    NSInteger gen = [state[@"morphGen"] integerValue] + 1;
    state[@"morphGen"] = @(gen);
    if (coverImage && !CGRectIsEmpty(coverFrame)) {
        state[@"coverImage"] = coverImage;
        state[@"coverFrame"] = [NSValue valueWithCGRect:coverFrame];
    }
    if (nativeTitle)
        state[@"titleFrame"] = [NSValue valueWithCGRect:
            [nativeTitle convertRect:nativeTitle.bounds toView:host]];
    if (nativeArtist)
        state[@"artistFrame"] = [NSValue valueWithCGRect:
            [nativeArtist convertRect:nativeArtist.bounds toView:host]];
    if (self.seedTitle) state[@"nativeTitleText"] = self.seedTitle;
    if (self.seedArtist) state[@"nativeArtistText"] = self.seedArtist;
    if (nativeTitle)
        state[@"titleScale"] = @(nativeTitle.font.pointSize /
            MAX(1.0, self.titleLabel.font.pointSize));
    if (nativeArtist)
        state[@"artistScale"] = @(nativeArtist.font.pointSize /
            MAX(1.0, self.artistLabel.font.pointSize));

    // Record (do not yet hide) the native chrome, and enter the
    // hierarchy so final frames can be computed. Everything below
    // runs synchronously before the next presented frame: the first
    // frame the user sees already has the real thumb/title/artist
    // sitting on the native cover/title/artist frames, the backdrop
    // at alpha 0 over the player's own backdrop, and the merged
    // chrome offset toward the player chrome -- no clone layer, no
    // opaque swap, no header already at its final position.
    YTMURecordHostChromeForLyrics(self, host);
    [host addSubview:self];
    [host bringSubviewToFront:self];
    self.morphing = NO;
    [self layoutIfNeeded];
    self.opened = YES;
    if (videoID.length) {
        [self ytmu_fetchLyricsForVideo:videoID];
    } else {
        self.statusText = @"No video playing";
        [self ytmu_updateEmptyState];
    }
    if (reduceMotion) {
        NSMutableArray *nativeViews = [NSMutableArray array];
        if (nativeTitle) [nativeViews addObject:nativeTitle];
        for (UILabel *copy in titleCopies)
            if (copy != nativeTitle) [nativeViews addObject:copy];
        if (nativeArtist) [nativeViews addObject:nativeArtist];
        if (state[@"nativeCoverView"]) [nativeViews addObject:state[@"nativeCoverView"]];
        YTMUHideNativeViewsForLyrics(self, nativeViews);
        YTMUFinishHideHostChromeForLyrics(self);
        sendDebugLog(@"[MUSIC] merged lyrics view in player surface (reduce motion, instant)");
        return;
    }
    sendDebugLog(@"[MUSIC] merged lyrics view in player surface (no VC)");
    self.morphing = YES;
    self.backgroundColor = [UIColor clearColor];
    self.opaque = NO;
    CGRect thumbFinal = self.thumbView.frame;
    CGRect titleFinal = self.titleLabel.frame;
    CGRect artistFinal = self.artistLabel.frame;
    CGRect coverInSelf = CGRectIsEmpty(coverFrame) ? CGRectZero
        : [host convertRect:coverFrame toView:self];
    CGRect titleNative = [state[@"titleFrame"] CGRectValue];
    CGRect artistNative = [state[@"artistFrame"] CGRectValue];
    if (!CGRectIsEmpty(titleNative))
        titleNative = [host convertRect:titleNative toView:self];
    if (!CGRectIsEmpty(artistNative))
        artistNative = [host convertRect:artistNative toView:self];
    BOOL travelCover = coverImage && !CGRectIsEmpty(coverInSelf);
    BOOL travelTitle = nativeTitle && self.seedTitle &&
                       !CGRectIsEmpty(titleNative);
    BOOL travelArtist = nativeArtist && self.seedArtist &&
                        !CGRectIsEmpty(artistNative);

    // Initial state of the REAL subviews.
    self.artworkImageView.alpha = self.artworkImageView.image ? 1 : 0;
    self.blurView.alpha = self.artworkImageView.image ? 1 : 0;
    for (UIView *v in [self ytmu_backdropRampViews]) v.alpha = 0;
    NSArray<UIView *> *chrome = [self ytmu_chromeViews];
    NSMutableArray *chromeAlphas = [NSMutableArray array];
    for (UIView *v in chrome) {
        [chromeAlphas addObject:@(v.alpha)];
        v.alpha = 0;
        v.transform = CGAffineTransformMakeTranslation(0, 28);
    }
    self.tableView.alpha = 0;
    self.emptyLabel.alpha = 0;
    self.tableView.transform = CGAffineTransformConcat(
        CGAffineTransformMakeScale(.98, .98),
        CGAffineTransformMakeTranslation(0, 12));
    if (travelCover) {
        self.thumbView.frame = coverInSelf;
        self.thumbView.layer.cornerRadius = 12;
        self.thumbView.alpha = 1;
    } else {
        self.thumbView.alpha = 0;
    }
    if (travelTitle) {
        if (![self.titleLabel.text isEqualToString:self.seedTitle])
            self.titleLabel.text = self.seedTitle;
        [self ytmu_placeLabel:self.titleLabel onNativeFrame:titleNative
                        scale:[state[@"titleScale"] doubleValue]];
    } else {
        self.titleLabel.alpha = 0;
    }
    if (travelArtist) {
        if (![self.artistLabel.text isEqualToString:self.seedArtist])
            self.artistLabel.text = self.seedArtist;
        [self ytmu_placeLabel:self.artistLabel onNativeFrame:artistNative
                        scale:[state[@"artistScale"] doubleValue]];
    } else {
        self.artistLabel.alpha = 0;
    }
    if (self.currentIndex >= 0)
        YTMUScrollTableToRow(self.tableView, (NSInteger)self.lyrics.count,
                             self.currentIndex, YES);
    // Swap frame: the real thumb/title/artist now occupy the native
    // frames, so the native three hide underneath them. Nothing
    // else native hides -- overlay/controls/footer fade in place.
    NSMutableArray *nativeViews = [NSMutableArray array];
    if (travelTitle) [nativeViews addObject:nativeTitle];
    for (UILabel *copy in titleCopies)
        if (copy != nativeTitle) [nativeViews addObject:copy];
    if (travelArtist) [nativeViews addObject:nativeArtist];
    if (travelCover && state[@"nativeCoverView"])
        [nativeViews addObject:state[@"nativeCoverView"]];
    YTMUHideNativeViewsForLyrics(self, nativeViews);

    __weak typeof(self) weakSelf = self;
    void (^finishOpen)(void) = ^{
        NSMutableDictionary *st = YTMUMorphState(weakSelf, NO);
        if (!weakSelf || [st[@"morphGen"] integerValue] != gen) return;
        if ([st[@"openFinishedGen"] integerValue] == gen) return;
        st[@"openFinishedGen"] = @(gen);
        weakSelf.morphing = NO;
        weakSelf.thumbView.alpha = 1;
        weakSelf.thumbView.transform = CGAffineTransformIdentity;
        weakSelf.titleLabel.alpha = 1;
        weakSelf.artistLabel.alpha = 1;
        weakSelf.tableView.alpha = 1;
        weakSelf.emptyLabel.alpha = 1;
        weakSelf.tableView.transform = CGAffineTransformIdentity;
        for (NSUInteger i = 0; i < chrome.count; i++) {
            chrome[i].alpha = [chromeAlphas[i] doubleValue];
            chrome[i].transform = CGAffineTransformIdentity;
        }
        for (UIView *v in [weakSelf ytmu_backdropViews]) v.alpha = 1;
        weakSelf.backgroundColor = YTMUBgBaseColor(weakSelf);
        weakSelf.opaque = YES;
        YTMUFinishHideHostChromeForLyrics(weakSelf);
        [weakSelf setNeedsLayout];
        [weakSelf layoutIfNeeded];
    };
    // One timeline: cover, title, artist, backdrop tint/blur, table
    // and both chromes move together over ~0.38s ease-in-out.
    [UIView animateWithDuration:.38 delay:0
        options:UIViewAnimationOptionCurveEaseInOut |
                UIViewAnimationOptionAllowUserInteraction |
                UIViewAnimationOptionBeginFromCurrentState
        animations:^{
            if (travelCover) {
                weakSelf.thumbView.frame = thumbFinal;
                weakSelf.thumbView.layer.cornerRadius = 7;
            } else {
                weakSelf.thumbView.alpha = 1;
            }
            if (travelTitle)
                [weakSelf ytmu_placeLabel:weakSelf.titleLabel
                             onFinalFrame:titleFinal];
            else
                weakSelf.titleLabel.alpha = 1;
            if (travelArtist)
                [weakSelf ytmu_placeLabel:weakSelf.artistLabel
                             onFinalFrame:artistFinal];
            else
                weakSelf.artistLabel.alpha = 1;
            for (UIView *v in [weakSelf ytmu_backdropViews]) v.alpha = 1;
            weakSelf.tableView.alpha = 1;
            weakSelf.emptyLabel.alpha = 1;
            weakSelf.tableView.transform = CGAffineTransformIdentity;
            for (NSUInteger i = 0; i < chrome.count; i++) {
                chrome[i].alpha = [chromeAlphas[i] doubleValue];
                chrome[i].transform = CGAffineTransformIdentity;
            }
            YTMUSetHostChromeAlphaFraction(weakSelf, 0);
        } completion:^(__unused BOOL finished) { finishOpen(); }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.46 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ finishOpen(); });
}

// Reopen during the close morph: land the old surface instantly so
// its hidden-chrome record is restored before the new surface hides
// chrome again (otherwise the new record captures hidden=YES and the
// player chrome never comes back).
- (void)ytmu_forceDetach {
    if (self.detachBlock) self.detachBlock();
}

- (void)willMoveToSuperview:(UIView *)newSuperview {
    [super willMoveToSuperview:newSuperview];
    if (!newSuperview && !self.closing) {
        // Host hierarchy torn down under us (player dismissed /
        // minimized out from under the merged page): restore
        // exactly what the morph hid before anything else, or the
        // recorded header/time/controls/footer and native
        // cover/title/artist stay hidden/alpha-0 for the next
        // player open and the morph record is orphaned on us.
        // Then stop the tick/stream rather than leaking on the
        // display link's retain of its target.
        YTMURestoreNativeViewsForLyrics(self);
        YTMURestoreHostChromeForLyrics(self);
        self.closing = YES;
        self.morphing = NO;
        if (g_mergedLyricsView == self) g_mergedLyricsView = nil;
        [self.displayLink invalidate];
        YTMUCancelLyricsStream(self.streamClient);
        self.streamClient = nil;
    }
}

- (void)ytmu_closeTapped:(UIButton *)sender {
    [self ytmu_closeAnimated:YES];
}

- (void)ytmu_closeAnimated:(BOOL)animated {
    if (self.closing) return;
    self.closing = YES;
    if (g_mergedLyricsView == self) g_mergedLyricsView = nil;
    UIView *host = self.superview;
    NSMutableDictionary *state = YTMUMorphState(self, YES);
    NSInteger gen = [state[@"morphGen"] integerValue] + 1;
    state[@"morphGen"] = @(gen);
    UIImage *coverImage = state[@"coverImage"];
    CGRect coverFrame = [state[@"coverFrame"] CGRectValue];
    // Strong capture: restoring hidden host chrome must happen even
    // if every other owner lets go mid-animation.
    void (^detach)(void) = ^{
        NSMutableDictionary *st = YTMUMorphState(self, NO);
        if ([st[@"detachedGen"] integerValue] == gen) return;
        st[@"detachedGen"] = @(gen);
        self.morphing = NO;
        if (!g_mergedLyricsView || g_mergedLyricsView == self) {
            // Landing swap frame: the real thumb/title/artist are
            // back on the native frames, so the native three and the
            // native chrome return verbatim as this view leaves.
            YTMURestoreNativeViewsForLyrics(self);
            YTMURestoreHostChromeForLyrics(self);
        }
        [self.displayLink invalidate];
        YTMUCancelLyricsStream(self.streamClient);
        self.streamClient = nil;
        if (self.isLoading && [g_globalLoadingVideoID isEqualToString:self.videoID])
            YTMUReleaseGlobalFetch();
        self.detachBlock = nil;
        [self removeFromSuperview];
    };
    self.detachBlock = detach;
    if (!animated || UIAccessibilityIsReduceMotionEnabled() || !host) {
        detach();
        return;
    }
    // Rapid close mid-open (or any in-flight morph): freeze the real
    // subviews and native chrome at their presented values first, so
    // the reverse timeline starts from the screen, not the model.
    YTMUCapturePresentationState(self);
    YTMUCaptureHostChromeAlpha(self);
    self.morphing = YES;
    CGRect coverInSelf = CGRectIsEmpty(coverFrame) ? CGRectZero
        : [host convertRect:coverFrame toView:self];
    CGRect titleNative = [state[@"titleFrame"] CGRectValue];
    CGRect artistNative = [state[@"artistFrame"] CGRectValue];
    if (!CGRectIsEmpty(titleNative))
        titleNative = [host convertRect:titleNative toView:self];
    if (!CGRectIsEmpty(artistNative))
        artistNative = [host convertRect:artistNative toView:self];
    CGFloat titleScale = [state[@"titleScale"] doubleValue] ?: 1;
    CGFloat artistScale = [state[@"artistScale"] doubleValue] ?: 1;
    BOOL travelCover = coverImage && !CGRectIsEmpty(coverInSelf);
    BOOL travelTitle = !CGRectIsEmpty(titleNative) &&
                       (state[@"nativeTitleText"] || self.titleLabel.text.length);
    BOOL travelArtist = !CGRectIsEmpty(artistNative) &&
                        (state[@"nativeArtistText"] || self.artistLabel.text.length);
    if (travelTitle && state[@"nativeTitleText"] &&
        ![self.titleLabel.text isEqualToString:state[@"nativeTitleText"]])
        self.titleLabel.text = state[@"nativeTitleText"];
    if (travelArtist && state[@"nativeArtistText"] &&
        ![self.artistLabel.text isEqualToString:state[@"nativeArtistText"]])
        self.artistLabel.text = state[@"nativeArtistText"];
    self.backgroundColor = [UIColor clearColor];
    self.opaque = NO;
    // Native chrome fades back in place on the same timeline; the
    // native cover/title/artist stay hidden until the landing swap.
    YTMUBeginShowHostChromeForLyrics(self);
    NSArray<UIView *> *chrome = [self ytmu_chromeViews];
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:.38 delay:0
        options:UIViewAnimationOptionCurveEaseInOut |
                UIViewAnimationOptionAllowUserInteraction |
                UIViewAnimationOptionBeginFromCurrentState
        animations:^{
            if (travelCover) {
                weakSelf.thumbView.frame = coverInSelf;
                weakSelf.thumbView.layer.cornerRadius = 12;
            } else {
                weakSelf.thumbView.alpha = 0;
            }
            if (travelTitle)
                [weakSelf ytmu_placeLabel:weakSelf.titleLabel
                            onNativeFrame:titleNative scale:titleScale];
            else
                weakSelf.titleLabel.alpha = 0;
            if (travelArtist)
                [weakSelf ytmu_placeLabel:weakSelf.artistLabel
                            onNativeFrame:artistNative scale:artistScale];
            else
                weakSelf.artistLabel.alpha = 0;
            for (UIView *v in [weakSelf ytmu_backdropRampViews]) v.alpha = 0;
            weakSelf.tableView.alpha = 0;
            weakSelf.emptyLabel.alpha = 0;
            weakSelf.tableView.transform = CGAffineTransformConcat(
                CGAffineTransformMakeScale(.98, .98),
                CGAffineTransformMakeTranslation(0, 12));
            for (UIView *v in chrome) {
                v.alpha = 0;
                v.transform = CGAffineTransformMakeTranslation(0, 28);
            }
            YTMUSetHostChromeAlphaFraction(weakSelf, 1);
        } completion:^(__unused BOOL finished) {
            NSMutableDictionary *st = YTMUMorphState(weakSelf, NO);
            if (weakSelf && [st[@"morphGen"] integerValue] != gen) return;
            detach();
        }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.46 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSMutableDictionary *st = YTMUMorphState(self, NO);
        if ([st[@"morphGen"] integerValue] == gen) detach();
    });
}

#pragma mark - Chrome actions

- (void)ytmu_prevTapped:(UIButton *)sender { YTMUTransportPrev(); }
- (void)ytmu_nextTapped:(UIButton *)sender { YTMUTransportNext(); }
- (void)ytmu_queueTapped:(UIButton *)sender { YTMUTransportQueue(); }
- (void)ytmu_playPauseTapped:(UIButton *)sender {
    if (YTMUTransportPlayPause(self.isPlaying)) {
        self.isPlaying = !self.isPlaying;
        YTMUSetPlayButtonPlaying(self.playButton, self.isPlaying, self);
    }
}
- (void)ytmu_singTapped:(UIButton *)sender {
    YTMUMergedSingCycleMode();
    YTMURefreshMergedSingButton(self.singButton, self);
}
- (void)ytmu_seekGesture:(UIGestureRecognizer *)gesture {
    CGFloat w = CGRectGetWidth(self.seekHitView.bounds);
    if (w <= 0) return;
    CGFloat total = 0;
    if (g_activePlayer &&
        [g_activePlayer respondsToSelector:@selector(currentVideoTotalMediaTime)])
        total = g_activePlayer.currentVideoTotalMediaTime;
    if (total <= 0) return;
    CGFloat frac = MIN(1., MAX(0., [gesture locationInView:self.seekHitView].x / w));
    double seekTime = frac * total;
    [[NSNotificationCenter defaultCenter] postNotificationName:@"YTMUSeekToTime"
                                                        object:@(seekTime)];
    g_currentPlaybackTime = seekTime;
    self.clockRawTime = seekTime;
    self.clockRawWall = CACurrentMediaTime();
    YTMUUpdateProgressViews(self.progressTrack, self.progressFill,
                            self.progressKnob, self.elapsedLabel, self.totalLabel);
}

#pragma mark - Metadata / artwork

- (void)ytmu_updateMetadata {
    // Priority: server meta > system now-playing > player videoDetails
    // > validated native seed labels > local media name. Badge text
    // (直播中 and family) is junk at every step and can never land in
    // either slot; a junk value already on a label is evicted below.
    NSString *title = self.lastSongTitle.length ? self.lastSongTitle : nil;
    NSString *artist = self.lastSongArtist.length ? self.lastSongArtist : nil;
    if (YTMUIsMetadataJunkText(title)) title = nil;
    if (YTMUIsMetadataJunkText(artist)) artist = nil;
    if (title.length && [title isEqualToString:artist]) artist = nil;
    if (!title.length || !artist.length) {
        @try {
            NSDictionary *info =
                [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
            id nt = info[MPMediaItemPropertyTitle] ?: info[@"title"];
            id na = info[MPMediaItemPropertyArtist] ?: info[@"artist"];
            if (!title.length && [nt isKindOfClass:[NSString class]] &&
                !YTMUIsMetadataJunkText(nt) &&
                !YTMUHeaderTextIsLyricLine(self.lyrics, nt))
                title = YTMUCleanVideoTitle(nt);
            if (!artist.length && [na isKindOfClass:[NSString class]] &&
                !YTMUIsMetadataJunkText(na) &&
                !YTMUHeaderTextIsLyricLine(self.lyrics, na))
                artist = YTMUCleanVideoTitle(na);
        } @catch (NSException *e) {}
    }
    if (YTMUIsMetadataJunkText(title)) title = nil;
    if (YTMUIsMetadataJunkText(artist)) artist = nil;
    if (title.length && [title isEqualToString:artist]) artist = nil;
    if (!title.length || !artist.length) {
        @try {
            YTPlayerViewController *player = g_activePlayer;
            if (player && [player respondsToSelector:@selector(playerResponse)]) {
                YTPlayerResponse *resp = player.playerResponse;
                if (resp && [resp respondsToSelector:@selector(playerData)]) {
                    YTIPlayerResponse *data = resp.playerData;
                    if (data && [data respondsToSelector:@selector(videoDetails)]) {
                        YTIVideoDetails *details = data.videoDetails;
                        if (details) {
                            if (!title.length &&
                                [details respondsToSelector:@selector(title)])
                                title = YTMUCleanVideoTitle(details.title);
                            if (!artist.length &&
                                [details respondsToSelector:@selector(author)])
                                artist = YTMUCleanVideoTitle(details.author);
                        }
                    }
                }
            }
        } @catch (NSException *e) {}
    }
    // The native labels the real header labels travelled from: exact
    // text the player was showing, no scrape needed.
    if (!title.length && !YTMUIsMetadataJunkText(self.seedTitle) &&
        !YTMUHeaderTextIsLyricLine(self.lyrics, self.seedTitle))
        title = self.seedTitle;
    if (!artist.length && !YTMUIsMetadataJunkText(self.seedArtist) &&
        !YTMUHeaderTextIsLyricLine(self.lyrics, self.seedArtist))
        artist = self.seedArtist;
    if (YTMUIsMetadataJunkText(title)) title = nil;
    if (YTMUIsMetadataJunkText(artist)) artist = nil;
    if (!title.length || !artist.length)
        YTMUFillFromLocalMediaName(self.videoID, &title, &artist);
    if (YTMUIsMetadataJunkText(title)) title = nil;
    if (YTMUIsMetadataJunkText(artist)) artist = nil;
    if (title.length && [title isEqualToString:artist]) artist = nil;
    if (title.length && ![self.titleLabel.text isEqualToString:title])
        self.titleLabel.text = title;
    else if (!title.length &&
             (YTMUIsMetadataJunkText(self.titleLabel.text) ||
              YTMUHeaderTextIsLyricLine(self.lyrics, self.titleLabel.text)))
        self.titleLabel.text = @"";
    if (artist.length && ![self.artistLabel.text isEqualToString:artist])
        self.artistLabel.text = artist;
    else if (!artist.length &&
             (YTMUIsMetadataJunkText(self.artistLabel.text) ||
              YTMUHeaderTextIsLyricLine(self.lyrics, self.artistLabel.text)))
        self.artistLabel.text = @"";
}

- (void)ytmu_requestArtworkOnce:(NSString *)videoID {
    if (!videoID.length) return;
    if ([self.artAskedID isEqualToString:videoID]) return;
    self.artAskedID = videoID;
    __weak typeof(self) weakSelf = self;
    YTMULoadArtworkForVideo(videoID, ^(UIImage *img, NSString *vid) {
        [weakSelf ytmu_applyArtwork:img forVideoID:vid];
    });
}

- (void)ytmu_applyArtwork:(UIImage *)img forVideoID:(NSString *)videoID {
    if (!img || !videoID.length || self.closing) return;
    if (![videoID isEqualToString:self.artworkVideoID]) {
        NSString *cur = YTMUResolveCurrentVideoID();
        if (cur.length && [videoID isEqualToString:cur]) {
            self.artworkVideoID = videoID;
        } else {
            return;
        }
    }
    // The real thumbView is the travelling cover, so artwork arrival
    // mid-morph updates it (and the close morph's recorded image)
    // in place -- landing never swaps wrong art for correct art.
    YTMUSetThumbnailImage(self.thumbView, img);
    NSMutableDictionary *morphState = YTMUMorphState(self, NO);
    if (morphState) morphState[@"coverImage"] = img;
    [UIView transitionWithView:self.artworkImageView duration:0.4
        options:UIViewAnimationOptionTransitionCrossDissolve
        animations:^{ self.artworkImageView.image = img; } completion:nil];
    self.artworkVideoID = videoID;
    if (YTMUProbeArtworkBrightness(img)) {
        if (!self.morphing)
            self.backgroundColor = self.opaque ? YTMUBgBaseColor(self)
                                               : [UIColor clearColor];
        self.blurView.effect =
            [UIBlurEffect effectWithStyle:YTMUBgBlurStyle(self)];
        self.darkOverlay.backgroundColor = YTMUBgOverlayColor(self);
        [self ytmu_refreshInk];
        [self.tableView reloadData];
    }
    self.songTintView = YTMUApplySongTint(img, self, self.blurView,
                                          self.songTintView);
}

#pragma mark - Fetch (same stream, same caches, no controller)

- (void)ytmu_refreshProviderNamesForVideo:(NSString *)videoID {
    // Cache-path songs never ran a stream, so providerNames stayed nil
    // and the menu showed only Auto (Chiu 2027-01-03). RAM store first,
    // else one-shot pdata fetch to fill names + lyrics.
    NSArray *names = YTMUProviderNamesForVideo(videoID);
    if (names.count) {
        self.providerNames = names;
        [self ytmu_refreshProviderLabel];
        return;
    }
    NSString *urlStr = [NSString stringWithFormat:@"%@/api/lyrics/stream?v=%@&lang=%@&pdata=1",
        YTMUApiBase(), YTMUUrlEncode(videoID), YTMUUrlEncode(YTMUTargetLang())];
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:urlStr]
        completionHandler:^(NSData *data, NSURLResponse *res, NSError *err) {
            if (err || !data.length) return;
            NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            NSRange want = [text rangeOfString:@"data: "];
            if (want.location == NSNotFound) return;
            NSString *body = [[text substringFromIndex:want.location + want.length]
                componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]].firstObject;
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:
                [body dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
            NSArray *entries = json[@"providers"];
            if (![entries isKindOfClass:[NSArray class]] || !entries.count) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![weakSelf.videoID isEqualToString:videoID]) return;
                YTMUProviderLyricsStore(videoID, entries);
                [weakSelf ytmu_applyProviderPayload:json];
            });
        }] resume];
}
- (void)ytmu_fetchLyricsForVideo:(NSString *)videoID {
    if (!videoID.length || self.closing) return;
    if (!g_lyricsCache) g_lyricsCache = [[NSMutableDictionary alloc] init];
    if (![videoID isEqualToString:self.videoID]) {
        self.providerNames = nil;
        self.providerIndex = -1;
        self.lastProvider = nil;
    }
    self.videoID = videoID;
    self.artworkVideoID = videoID;
    NSDictionary *menuHit = YTMUProviderMenuHit(videoID);
    if (menuHit) [self ytmu_applyProviderPayload:menuHit];
    else [self ytmu_refreshProviderLabel];
    [self ytmu_refreshLikeForCurrentVideo];
    [self ytmu_refreshOffsetLabel];
    [self ytmu_requestArtworkOnce:videoID];
    [self ytmu_updateMetadata];
    [self ytmu_refreshProviderNamesForVideo:videoID];
    if (g_lyricsCache[videoID]) {
        self.statusText = @"";
        self.isLoading = NO;
        [self ytmu_applyLyrics:g_lyricsCache[videoID] forVideoID:videoID];
        return;
    }
    if (YTMULyricsCacheEnabled()) {
        NSArray *fileCached = YTMULyricsCacheLoad(videoID);
        if (fileCached) {
            g_lyricsCache[videoID] = fileCached;
            self.statusText = @"";
            self.isLoading = NO;
            [self ytmu_applyLyrics:fileCached forVideoID:videoID];
            return;
        }
    }
    self.statusText = @"Loading...";
    [self ytmu_updateEmptyState];
    if (g_globalLoadingInFlight &&
        [g_globalLoadingVideoID isEqualToString:videoID]) {
        if (g_loadingSince &&
            [[NSDate date] timeIntervalSinceDate:g_loadingSince] > 45) {
            sendDebugLog(@"[WARN] Reclaiming stale global fetch slot");
            YTMUReleaseGlobalFetch();
        } else {
            // Another surface owns the fetch; its YTMULyricsDidLoad
            // lands here too.
            self.statusText = @"Waiting...";
            [self ytmu_updateEmptyState];
            return;
        }
    }
    if (self.isLoading && [self.streamVideoID isEqualToString:videoID])
        return;
    g_globalLoadingInFlight = YES;
    g_globalLoadingVideoID = videoID;
    g_loadingSince = [NSDate date];
    self.isLoading = YES;
    [self ytmu_openStreamForVideo:videoID force:NO];
}

- (void)ytmu_openStreamForVideo:(NSString *)videoID force:(BOOL)force {
    [self ytmu_cancelStream];
    self.streamVideoID = videoID;
    self.streamGotLyrics = NO;
    NSString *jwt = [YTMUTurnstileManager sharedManager].jwtToken;
    BOOL streamTranslate = YTMULyricsStreamTranslateEnabled() && !YTMUTranslateOffForSong(videoID);
    NSMutableString *url = [NSMutableString stringWithFormat:
        @"%@/api/lyrics/stream?v=%@&lang=%@%@&tstream=%d&loc=%@",
        YTMUApiBase(), YTMUUrlEncode(videoID),
        YTMUUrlEncode(YTMUTargetLang()), YTMUAutoZhParam(),
        streamTranslate ? 1 : 0,
        YTMUUrlEncode(YTMUTargetLang())];
    if (force) [url appendString:@"&force=1"];
    if (jwt.length) [url appendFormat:@"&jwt=%@", YTMUUrlEncode(jwt)];
    sendDebugLog([NSString stringWithFormat:
        @"[MUSIC] merged view streaming %@ for %@",
        streamTranslate ? @"lyrics + translation" : @"lyrics", videoID]);
    __weak typeof(self) weakSelf = self;
    self.streamClient = YTMUOpenLyricsStream([NSURL URLWithString:url],
        ^(NSString *name, NSDictionary *json) {
            [weakSelf ytmu_handleStreamEvent:name json:json forVideoID:videoID];
        },
        ^{ [weakSelf ytmu_streamFallbackForVideo:videoID jwt:jwt]; },
        ^{ [weakSelf ytmu_streamFallbackForVideo:videoID jwt:jwt]; });
    if (!jwt.length)
        [[YTMUTurnstileManager sharedManager] getJWTTokenWithCompletion:nil];
}

- (void)ytmu_cancelStream {
    YTMUCancelLyricsStream(self.streamClient);
    self.streamClient = nil;
    self.streamVideoID = nil;
    self.streamFallbackUsed = NO;
}

- (void)ytmu_streamFallbackForVideo:(NSString *)videoID jwt:(NSString *)jwt {
    if (self.closing) return;
    if (![self.streamVideoID isEqualToString:videoID]) return;
    if (self.streamGotLyrics) {
        // Partial result beats nothing, but the fetch slot must not
        // stay claimed by a stream that already ended.
        self.isLoading = NO;
        if ([g_globalLoadingVideoID isEqualToString:videoID])
            YTMUReleaseGlobalFetch();
        return;
    }
    if (self.streamFallbackUsed) return;
    if (![self.videoID isEqualToString:videoID]) return;
    sendDebugLog(@"[WARN] merged view stream failed, blocking fetch");
    [self ytmu_cancelStream];
    self.streamFallbackUsed = YES;
    [self ytmu_blockingFetchForVideo:videoID jwt:jwt];
}

- (void)ytmu_blockingFetchForVideo:(NSString *)videoID jwt:(NSString *)jwt {
    NSString *fullURL = [NSString stringWithFormat:@"%@/api/lyrics?v=%@&lang=%@%@",
        YTMUApiBase(), videoID, YTMUUrlEncode(YTMUTargetLang()),
        YTMUAutoZhParam()];
    if (jwt.length)
        fullURL = [fullURL stringByAppendingFormat:@"&jwt=%@", jwt];
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:fullURL]
        completionHandler:^(NSData *data, NSURLResponse *res, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || strongSelf.closing) return;
            if ([g_globalLoadingVideoID isEqualToString:videoID])
                YTMUReleaseGlobalFetch();
            if (![strongSelf.videoID isEqualToString:videoID]) return;
            strongSelf.isLoading = NO;
            NSDictionary *dict = data
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil]
                : nil;
            if (dict && YTMULyricsIsUsable(dict[@"lyrics"], dict)) {
                strongSelf.statusText = @"";
                if (!g_lyricsCache)
                    g_lyricsCache = [[NSMutableDictionary alloc] init];
                g_lyricsCache[videoID] = dict[@"lyrics"];
                YTMULyricsCacheSave(videoID, dict[@"lyrics"]);
                id fs = dict[@"song"], fa = dict[@"artist"];
                if ([fs isKindOfClass:[NSString class]] && ((NSString *)fs).length)
                    strongSelf.lastSongTitle = fs;
                if ([fa isKindOfClass:[NSString class]] && ((NSString *)fa).length)
                    strongSelf.lastSongArtist = fa;
                [strongSelf ytmu_updateMetadata];
                [strongSelf ytmu_applyProviderPayload:dict];
                [strongSelf ytmu_applyLyrics:dict[@"lyrics"] forVideoID:videoID];
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:@"YTMULyricsDidLoad" object:videoID
                                userInfo:@{@"lyrics": dict[@"lyrics"]}];
            } else if (strongSelf.lyrics.count == 0) {
                strongSelf.statusText = err
                    ? @"[WARN] 網路錯誤 / Network error"
                    : @"[WARN] 找不到歌詞 / No lyrics found";
                [strongSelf ytmu_updateEmptyState];
            }
        });
    }] resume];
}

// Provider payload shapes (LyricsStream.x server contract +
// ytmu_applyProviderMeta:): `lyrics`/`done` carry {source}, `lyrics`
// and probe/check carry {providers: [{provider, ...}], saved}, `pdata`
// carries {found, providers: [{provider, lyrics}]}. The merged handler
// used to read only pdata + lyrics.source and ignore lyrics.providers,
// and the cached-lyrics path never ran a stream at all -- both left the
// button on its literal placeholder. One parser for every payload.
- (void)ytmu_applyProviderPayload:(NSDictionary *)json {
    if (![json isKindOfClass:[NSDictionary class]]) return;
    NSArray *entries = json[@"providers"] ?: json[@"cands"];
    if ([entries isKindOfClass:[NSArray class]] && entries.count) {
        NSMutableArray *names = [NSMutableArray array];
        for (id entry in entries) {
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            id n = entry[@"provider"];
            if ([n isKindOfClass:[NSString class]] &&
                ((NSString *)n).length && ![names containsObject:n])
                [names addObject:n];
        }
        if (names.count) self.providerNames = names;
    }
    id source = json[@"source"];
    id saved = json[@"saved"];
    if ([source isKindOfClass:[NSString class]] &&
        ((NSString *)source).length)
        self.lastProvider = source;
    else if (!self.lastProvider.length &&
             [saved isKindOfClass:[NSString class]] &&
             ((NSString *)saved).length)
        self.lastProvider = saved;
    if (self.lastProvider.length && self.providerNames.count) {
        NSInteger idx = [self.providerNames indexOfObject:self.lastProvider];
        self.providerIndex = (idx == NSNotFound) ? -1 : idx;
    }
    [self ytmu_refreshProviderLabel];
}

- (void)ytmu_handleStreamEvent:(NSString *)name
                          json:(NSDictionary *)json
                    forVideoID:(NSString *)videoID {
    if (self.closing || !json) return;
    if (![self.videoID isEqualToString:videoID]) return;
    if ([name isEqualToString:@"meta"]) {
        id fs = json[@"song"], fa = json[@"artist"];
        if ([fs isKindOfClass:[NSString class]] && ((NSString *)fs).length)
            self.lastSongTitle = fs;
        if ([fa isKindOfClass:[NSString class]] && ((NSString *)fa).length)
            self.lastSongArtist = fa;
        [self ytmu_updateMetadata];
        [self ytmu_applyProviderPayload:json];
        return;
    }
    if ([name isEqualToString:@"pdata"]) {
        NSArray *entries = json[@"providers"];
        if ([entries isKindOfClass:[NSArray class]] && entries.count) {
            YTMUProviderLyricsStore(videoID, entries);
            [self ytmu_applyProviderPayload:json];
        }
        return;
    }
    if ([name isEqualToString:@"lyrics"]) {
        NSArray *lyrics = json[@"lyrics"];
        if (![lyrics isKindOfClass:[NSArray class]] ||
            !YTMULyricsIsUsable(lyrics, json)) return;
        NSString *stage = [json[@"stage"] isKindOfClass:[NSString class]]
            ? json[@"stage"] : @"raw";
        BOOL stable = [stage isEqualToString:@"final"] ||
                      [stage isEqualToString:@"cached"];
        if (!self.streamGotLyrics) self.statusText = @"";
        self.streamGotLyrics = YES;
        id fs = json[@"song"], fa = json[@"artist"];
        if ([fs isKindOfClass:[NSString class]] && ((NSString *)fs).length)
            self.lastSongTitle = fs;
        if ([fa isKindOfClass:[NSString class]] && ((NSString *)fa).length)
            self.lastSongArtist = fa;
        [self ytmu_updateMetadata];
        if (!g_lyricsCache) g_lyricsCache = [[NSMutableDictionary alloc] init];
        if (stable || !g_lyricsCache[videoID]) {
            g_lyricsCache[videoID] = lyrics;
            if (stable) YTMULyricsCacheSave(videoID, lyrics);
        }
        [self ytmu_applyProviderPayload:json];
        BOOL firstPaint = (self.lyrics.count == 0);
        [self ytmu_applyLyrics:lyrics forVideoID:videoID];
        if (stable) [self ytmu_endRetranslate:YES];
        if (firstPaint) {
            [[NSNotificationCenter defaultCenter]
                postNotificationName:@"YTMULyricsDidLoad" object:videoID
                            userInfo:@{@"lyrics": lyrics}];
        }
        return;
    }
    if ([name isEqualToString:@"tline"]) {
        NSInteger row = [json[@"row"] integerValue];
        id text = json[@"text"];
        if (![text isKindOfClass:[NSString class]]) return;
        if (row < 0 || row >= (NSInteger)self.lyrics.count) return;
        NSDictionary *line = self.lyrics[row];
        if (![line isKindOfClass:[NSDictionary class]]) return;
        NSString *oldTranslated =
            [line[@"translated"] isKindOfClass:[NSString class]]
                ? line[@"translated"] : @"";
        NSMutableDictionary *updated = [line mutableCopy];
        if (((NSString *)text).length) updated[@"translated"] = text;
        else [updated removeObjectForKey:@"translated"];
        NSMutableArray *lyrics = [self.lyrics mutableCopy];
        lyrics[row] = updated;
        self.lyrics = lyrics;
        self.lastAppliedLyrics = lyrics;
        YTMULyricsCell *cell = [self.tableView
            cellForRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:0]];
        if (!cell) return;
        NSString *rawText = [updated[@"text"] isKindOfClass:[NSString class]]
            ? updated[@"text"] : @"";
        if (((NSString *)text).length && ![text isEqualToString:rawText] &&
            !YTMUTranslateOffForSong(videoID) &&
            !YTMULyricsTextSameLanguageAsTarget(rawText) &&
            !YTMUIsInstrumentalLyric(updated)) {
            cell.transLabel.text = text;
            cell.transLabel.hidden = NO;
            [self ytmu_typewriterArmRow:row text:text oldText:oldTranslated];
        } else {
            cell.transLabel.text = @"";
            cell.transLabel.hidden = YES;
        }
        return;
    }
    if ([name isEqualToString:@"done"]) {
        [self ytmu_applyProviderPayload:json];
        BOOL ok = [json[@"ok"] boolValue];
        [self ytmu_endRetranslate:ok];
        [self ytmu_cancelStream];
        self.isLoading = NO;
        if ([g_globalLoadingVideoID isEqualToString:videoID])
            YTMUReleaseGlobalFetch();
        if (!ok && !self.streamGotLyrics) {
            self.statusText = @"[WARN] 找不到歌詞 / No lyrics found";
            [self ytmu_updateEmptyState];
        }
        return;
    }
}

- (void)ytmu_applyLyrics:(NSArray *)newLyrics forVideoID:(NSString *)videoID {
    if (self.closing || !newLyrics) return;
    if (newLyrics == self.lastAppliedLyrics && self.lyrics.count) return;
    NSUInteger previousCount = self.lyrics.count;
    BOOL songChanged = ![videoID isEqualToString:self.videoID] ||
                       previousCount == 0;
    self.lyrics = newLyrics;
    self.lastAppliedLyrics = newLyrics;
    NSUInteger count = 0;
    self.timingTable = YTMUBuildTimingTable(newLyrics, &count);
    self.timingCount = count;
    CGFloat fitWidth = [self ytmu_lyricRowWidth];
    if (fitWidth > 0) {
        s_lyricFontSize = YTMUFitFontSizeForLines(newLyrics, fitWidth);
        self.fittedRowWidth = fitWidth;
    } else {
        s_lyricFontSize = YTMULyricsStyleFontMax();
        self.fittedRowWidth = 0;
    }
    BOOL hasTimestamp = NO;
    for (NSDictionary *l in newLyrics) {
        if ([l[@"time"] doubleValue] > 0 || [l[@"startTimeMs"] doubleValue] > 0) {
            hasTimestamp = YES;
            break;
        }
    }
    self.isSynced = hasTimestamp;
    if (!self.isSynced) self.currentIndex = -1;
    self.activeIndexes = nil;
    self.lastSungRow = -1;
    for (UITableViewCell *visible in self.tableView.visibleCells) {
        if ([visible isKindOfClass:[YTMULyricsCell class]])
            [(YTMULyricsCell *)visible ytmu_setDistanceAlpha:1.0];
    }
    if (songChanged && newLyrics.count > 0) {
        [UIView transitionWithView:self.tableView duration:0.28
            options:UIViewAnimationOptionTransitionCrossDissolve
            animations:^{ [self.tableView reloadData]; } completion:nil];
    } else {
        [self.tableView reloadData];
    }
    [self ytmu_updateEmptyState];
    [self ytmu_refreshProviderLabel];
    sendDebugLog([NSString stringWithFormat:
        @"[MUSIC] merged view lyrics applied rows=%lu synced=%d",
        (unsigned long)newLyrics.count, self.isSynced]);
    [self ytmu_tick];
}

- (CGFloat)ytmu_lyricRowWidth {
    CGFloat w = CGRectGetWidth(self.tableView.bounds);
    if (w <= 0) return 0;
    return MAX(80.0, w - YTMULyricGutterLeading() - YTMULyricGutterTrailing());
}

- (void)ytmu_refitFontSize {
    if (self.lyrics.count == 0) return;
    CGFloat w = [self ytmu_lyricRowWidth];
    if (w <= 0 || fabs(w - self.fittedRowWidth) < 0.5) return;
    self.fittedRowWidth = w;
    CGFloat size = YTMUFitFontSizeForLines(self.lyrics, w);
    if (fabs(size - s_lyricFontSize) < 0.01) return;
    s_lyricFontSize = size;
    [self.tableView reloadData];
}

- (void)ytmu_defaultsChanged:(NSNotification *)note {
    // Live style switch: refit type, reload rows, re-ink chrome.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.closing) return;
        self.fittedRowWidth = 0;
        [self ytmu_refitFontSize];
        [self.tableView reloadData];
        [self ytmu_refreshInk];
        [self setNeedsLayout];
        [self ytmu_tick];
    });
}

- (void)ytmu_songDidChange:(NSNotification *)note {
    NSString *videoID = note.object;
    if (![videoID isKindOfClass:[NSString class]] || !videoID.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.closing) return;
        if ([videoID isEqualToString:self.videoID] && self.lyrics.count) return;
        [self ytmu_cancelStream];
        self.currentIndex = -1;
        self.activeIndexes = nil;
        self.lastSungRow = -1;
        self.lyrics = @[];
        self.lastAppliedLyrics = nil;
        NSUInteger count = 0;
        self.timingTable = YTMUBuildTimingTable(self.lyrics, &count);
        self.timingCount = count;
        [self.tableView reloadData];
        self.artworkImageView.image = nil;
        self.thumbView.image = nil;
        self.artAskedID = nil;
        g_ytmu_bgLight = -1;
        s_ytmuArtworkMean = nil;
        [self ytmu_refreshInk];
        self.clockRawTime = 0;
        self.clockRawWall = 0;
        self.userScrolledLyrics = NO;
        self.isLoading = NO;
        self.lastSongTitle = nil;
        self.lastSongArtist = nil;
        self.seedTitle = nil;
        self.seedArtist = nil;
        self.titleLabel.text = @"";
        self.artistLabel.text = @"";
        self.statusText = @"";
        self.providerNames = nil;
        self.providerIndex = -1;
        self.lastProvider = nil;
        [self.typeRows removeAllObjects];
        [self ytmu_endRetranslate:NO];
        YTMUResetScrollTracking();
        [self ytmu_fetchLyricsForVideo:videoID];
    });
}

- (void)ytmu_lyricsDidLoad:(NSNotification *)note {
    if (self.closing) return;
    NSString *videoID = note.object;
    NSArray *lyrics = note.userInfo[@"lyrics"];
    if (!videoID || !lyrics) return;
    if (![videoID isEqualToString:g_currentVideoID]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.closing) return;
        self.statusText = @"";
        self.isLoading = NO;
        [self ytmu_applyLyrics:lyrics forVideoID:videoID];
    });
}

#pragma mark - Like / utility row (provider, retranslate, offset, taptic, FPS)

- (void)ytmu_refreshLikeButton {
    if (!self.likeButton) return;
    // 24pt glyph in a 40pt button: the old 29pt circle rivalled the
    // 72pt thumbnail. Liked takes the song accent, not solid green.
    UIImage *img = YTMUTransportGlyph(
        self.liked ? @"checkmark.circle.fill" : @"plus.circle", 24);
    UIColor *tint = self.liked ? YTMUChromeAccent(0.25, self)
                               : YTMULyricInk(0.97, 0.97, self);
    YTMUSetButtonGlyph(self.likeButton, img, @"+", tint);
    if (![self.likeButton.tintColor isEqual:tint])
        self.likeButton.tintColor = tint;
    NSString *a11y = self.liked ? @"Liked" : @"Like";
    if (![self.likeButton.accessibilityLabel isEqualToString:a11y])
        self.likeButton.accessibilityLabel = a11y;
}
- (BOOL)ytmu_persistedLikedForVideo:(NSString *)videoID {
    if (!videoID.length) return NO;
    NSDictionary *prefs = [[NSUserDefaults standardUserDefaults]
        dictionaryForKey:@"YTMUltimate"];
    return [prefs[[@"like_" stringByAppendingString:videoID]] boolValue];
}
- (void)ytmu_setPersistedLiked:(BOOL)liked forVideo:(NSString *)videoID {
    if (!videoID.length) return;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *prefs = [[defaults dictionaryForKey:@"YTMUltimate"]
        mutableCopy] ?: [NSMutableDictionary dictionary];
    NSString *key = [@"like_" stringByAppendingString:videoID];
    if (liked) prefs[key] = @YES; else [prefs removeObjectForKey:key];
    [defaults setObject:prefs forKey:@"YTMUltimate"];
}
// Find the native ELM like chip (hidden with the action row, but its
// gesture handler still toggles the real account like) and fire it.
// Returns NO when the chip/handler cannot be identified; the caller
// then keeps only the persisted visual state and logs it.
- (BOOL)ytmu_forwardNativeLikeTap {
    UIView *root = (g_activeNowPlayingVC && g_activeNowPlayingVC.isViewLoaded)
        ? g_activeNowPlayingVC.view : nil;
    if (!root) return NO;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    UIView *likeSegment = nil;
    NSUInteger visits = 0;
    while (stack.count && visits++ < 4000) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        NSString *label = v.accessibilityLabel.lowercaseString ?: @"";
        NSString *ident = v.accessibilityIdentifier.lowercaseString ?: @"";
        BOOL dislike = [label containsString:@"dislike"] ||
                       [ident containsString:@"dislike"] ||
                       [label containsString:@"不喜歡"];
        BOOL like = !dislike &&
            ([label isEqualToString:@"like"] || [ident containsString:@"like"] ||
             [label isEqualToString:@"喜歡"] || [label isEqualToString:@"已喜歡"]);
        // Identity exclusion: our own like button is labelled "Like" and
        // lives inside the scanned hierarchy; forwarding to it (or to any
        // of our controls) would re-enter ytmu_likeTapped:. The native
        // chip is matched by elimination, never by being ours. (Not a
        // whole-subtree prune: the morph may reparent native chrome into
        // this view, and that chip must stay findable.)
        if (like && v != self.likeButton && v != self.providerButton &&
            v.gestureRecognizers.count) { likeSegment = v; break; }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    if (!likeSegment) {
        sendDebugLog(@"[MUSIC] like: native ELM chip not identified, persisted state only");
        return NO;
    }
    for (UIGestureRecognizer *gr in likeSegment.gestureRecognizers) {
        id targets = nil;
        @try { targets = [gr valueForKey:@"_targets"]; } @catch (__unused id e) {}
        for (id pair in targets) {
            id target = nil;
            @try { target = [pair valueForKey:@"_target"]; } @catch (__unused id e) {}
            if (target && target != self &&
                [target respondsToSelector:@selector(handleTap)]) {
                sendDebugLog([NSString stringWithFormat:
                    @"[MUSIC] like: forwarding native ELM tap via %@",
                    NSStringFromClass([target class])]);
                [target performSelector:@selector(handleTap)];
                return YES;
            }
        }
    }
    sendDebugLog(@"[MUSIC] like: chip found but no handleTap target");
    return NO;
}
- (void)ytmu_likeTapped:(UIButton *)sender {
    // Reentrancy guard: the forwarded native handleTap must never be able
    // to synchronously re-tap this button and toggle/forward again.
    static BOOL s_likeTapInFlight = NO;
    if (s_likeTapInFlight) return;
    s_likeTapInFlight = YES;
    self.liked = !self.liked;
    [self ytmu_setPersistedLiked:self.liked forVideo:self.videoID];
    [self ytmu_refreshLikeButton];
    [self ytmu_forwardNativeLikeTap];
    s_likeTapInFlight = NO;
}
- (void)ytmu_refreshLikeForCurrentVideo {
    self.liked = [self ytmu_persistedLikedForVideo:self.videoID];
    [self ytmu_refreshLikeButton];
}

- (void)ytmu_refreshProviderLabel {
    NSString *name = self.lastProvider;
    if (!name.length && self.providerIndex >= 0 &&
        self.providerIndex < (NSInteger)self.providerNames.count)
        name = self.providerNames[self.providerIndex];
    // Unknown source and no candidate list: hide the whole section
    // (layout collapses it) instead of showing a placeholder word.
    // Candidates known but current unknown reads "Auto", not a guess.
    // Lyrics already on screen from cache also read "Auto": the
    // cache path never runs a stream, so no source ever arrives and
    // the section used to vanish for the whole song.
    // Provider controls live in the ••• menu now; the pill buttons
    // stay hidden and only carry title/enabled state for the menu.
    self.providerButton.hidden = YES;
    self.providerPrevButton.hidden = YES;
    self.providerNextButton.hidden = YES;
    [self.providerButton setTitle:name.length ? name : @"Auto"
                         forState:UIControlStateNormal];
    BOOL has = self.providerNames.count > 1;
    self.providerPrevButton.enabled = has;
    self.providerNextButton.enabled = has;
    CGFloat a = has ? 1.0 : 0.35;
    self.providerPrevButton.alpha = a;
    self.providerNextButton.alpha = a;
}
- (void)ytmu_applyProviderNamed:(NSString *)name {
    if (!name.length || !self.videoID.length) return;
    NSArray *lyrics = YTMUProviderLyricsForProvider(self.videoID, name);
    if (!lyrics.count) {
        sendDebugLog([NSString stringWithFormat:
            @"[MUSIC] provider %@ has no RAM lyrics for %@", name, self.videoID]);
        return;
    }
    self.lastProvider = name;
    self.providerIndex = [self.providerNames indexOfObject:name];
    [self.typeRows removeAllObjects];
    [self ytmu_applyLyrics:lyrics forVideoID:self.videoID];
    [self ytmu_refreshProviderLabel];
    sendDebugLog([NSString stringWithFormat:@"[MUSIC] provider switched to %@", name]);
}
- (void)ytmu_providerStepTapped:(UIButton *)sender {
    if (self.providerNames.count < 2) return;
    NSInteger idx = self.providerIndex;
    if (idx < 0) idx = self.lastProvider
        ? (NSInteger)[self.providerNames indexOfObject:self.lastProvider] : 0;
    if (idx == NSNotFound) idx = 0;
    idx = (idx + sender.tag + (NSInteger)self.providerNames.count) %
          (NSInteger)self.providerNames.count;
    [self ytmu_applyProviderNamed:self.providerNames[idx]];
}
- (void)ytmu_providerMenuTapped:(UIButton *)sender {
    // Reentrancy guard (crash 2026-12-27 21:03, stack-overflow loop):
    // this handler is sender's own TouchUpInside target-action, and the
    // sendActionsForControlEvents: below -- meant only to pop the menu
    // just installed -- re-fires every TouchUpInside action, including
    // this one. showsMenuAsPrimaryAction does not suppress programmatic
    // sendActions, so each pass rebuilt the UIActions and sent again
    // until the stack guard page. The removeTarget around the send is
    // the actual break; this guard catches any other re-entry path.
    static BOOL s_providerMenuInFlight = NO;
    if (s_providerMenuInFlight) return;
    s_providerMenuInFlight = YES;
    if (@available(iOS 14.0, *)) {
        NSMutableArray *actions = [NSMutableArray array];
        __weak typeof(self) weakSelf = self;
        for (NSString *name in self.providerNames) {
            BOOL current = [name isEqualToString:self.lastProvider];
            UIAction *a = [UIAction actionWithTitle:name image:nil
                identifier:nil handler:^(__kindof UIAction *action) {
                    [weakSelf ytmu_applyProviderNamed:name];
                }];
            a.state = current ? UIMenuElementStateOn : UIMenuElementStateOff;
            [actions addObject:a];
        }
        [actions addObject:[UIAction actionWithTitle:@"Auto (reload)"
            image:nil identifier:nil handler:^(__kindof UIAction *action) {
                [weakSelf ytmu_forceReloadLyrics];
            }]];
        sender.menu = [UIMenu menuWithTitle:@"Lyric providers" children:actions];
        sender.showsMenuAsPrimaryAction = YES;
        // Pop the menu without re-firing our own handler: detach this
        // target-action for the duration of the programmatic send, then
        // restore it (later real taps present the menu as primary action
        // and do not reach this handler).
        [sender removeTarget:self action:@selector(ytmu_providerMenuTapped:)
            forControlEvents:UIControlEventTouchUpInside];
        [sender sendActionsForControlEvents:UIControlEventTouchUpInside];
        [sender addTarget:self action:@selector(ytmu_providerMenuTapped:)
            forControlEvents:UIControlEventTouchUpInside];
    } else {
        [self ytmu_providerStepTapped:self.providerNextButton];
    }
    s_providerMenuInFlight = NO;
}
- (void)ytmu_forceReloadLyrics {
    if (!self.videoID.length) return;
    [g_lyricsCache removeObjectForKey:self.videoID];
    YTMUProviderLyricsDrop(self.videoID);
    self.providerNames = nil;
    self.providerIndex = -1;
    self.lastProvider = nil;
    [self.typeRows removeAllObjects];
    [self ytmu_refreshProviderLabel];
    g_globalLoadingInFlight = YES;
    g_globalLoadingVideoID = self.videoID;
    g_loadingSince = [NSDate date];
    self.isLoading = YES;
    self.statusText = @"Loading...";
    [self ytmu_updateEmptyState];
    [self ytmu_openStreamForVideo:self.videoID force:YES];
}

- (void)ytmu_retranslateTapped:(UIButton *)sender {
    if (!self.videoID.length || s_retranslateRunning || self.isLoading) return;
    s_retranslateRunning = YES;
    self.retranslateButton.alpha = 0.35;
    self.retranslateButton.enabled = NO;
    g_globalLoadingInFlight = YES;
    g_globalLoadingVideoID = self.videoID;
    g_loadingSince = [NSDate date];
    self.isLoading = YES;
    sendDebugLog([NSString stringWithFormat:
        @"[MUSIC] merged retranslate requested for %@", self.videoID]);
    [self ytmu_openStreamForVideo:self.videoID force:YES];
    NSString *videoID = self.videoID;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (s_retranslateRunning &&
            [weakSelf.videoID isEqualToString:videoID])
            [weakSelf ytmu_endRetranslate:NO];
    });
}
- (void)ytmu_endRetranslate:(BOOL)ok {
    if (!s_retranslateRunning) return;
    s_retranslateRunning = NO;
    self.retranslateButton.alpha = 1.0;
    self.retranslateButton.enabled = YES;
    sendDebugLog(ok ? @"[MUSIC] merged retranslate done"
                    : @"[WARN] merged retranslate watchdog/failed");
}

- (void)ytmu_refreshOffsetLabel {
    double offset = self.videoID.length
        ? YTMULyricsManualOffsetForVideoID(self.videoID) : 0;
    [self.offsetValueButton setTitle:
        fabs(offset) < 0.05 ? @"±0.0s"
            : [NSString stringWithFormat:@"%+.1fs", offset]
        forState:UIControlStateNormal];
}
- (void)ytmu_offsetStepTapped:(UIButton *)sender {
    if (!self.videoID.length) return;
    double offset = YTMULyricsManualOffsetForVideoID(self.videoID) +
                    sender.tag * 0.5;
    offset = MAX(-30.0, MIN(30.0, offset));
    YTMULyricsSetOffsetForVideoID(self.videoID, offset);
    [self ytmu_refreshOffsetLabel];
}
- (void)ytmu_offsetValueTapped:(UIButton *)sender {
    [self ytmu_refreshOffsetLabel];
}
- (void)ytmu_offsetResetLongPress:(UILongPressGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateBegan || !self.videoID.length)
        return;
    YTMULyricsSetOffsetForVideoID(self.videoID, 0);
    [self ytmu_refreshOffsetLabel];
}

- (void)ytmu_refreshTapticButton {
    BOOL on = YTMUTapticSpeakerIsActive();
    self.tapticButton.tintColor = on
        ? YTMUChromeAccent(0.5, self)
        : [YTMULyricInk(0.9, 0.9, self) colorWithAlphaComponent:0.55];
}
- (void)ytmu_tapticTapped:(UIButton *)sender {
    if (YTMUTapticSpeakerIsActive()) YTMUTapticSpeakerStop();
    else YTMUTapticSpeakerPlay();
    [self ytmu_refreshTapticButton];
}

// Debug report for the ••• menu's "Copy debug data" (Chiu 2027-01-03):
// one paste-able snapshot of every Sing/haptics/lyrics state accessor, so
// a bug report carries the actual mode/source/cache state instead of a
// description of it. Read-only: touches no mode, cache, or preference.
#ifndef TWEAK_VERSION
#define TWEAK_VERSION unknown
#endif
#ifndef TWEAK_BUILD
#define TWEAK_BUILD 0
#endif
#ifndef YTMU_DBG_STR
#define YTMU_DBG_STR_(x) #x
#define YTMU_DBG_STR(x) YTMU_DBG_STR_(x)
#endif
- (NSString *)ytmu_debugReportText {
    NSString *vid = self.videoID.length ? self.videoID : g_currentVideoID;
    YTMUVocalSeparationManager *mgr = [YTMUVocalSeparationManager sharedInstance];
    YTMUVocalSeparationMode mode = mgr.selectedMode;
    NSString *modeName = mode == YTMUVocalSeparationModeBackgroundOnly
        ? @"instrumental (background only)"
        : mode == YTMUVocalSeparationModeVocalOnly
        ? @"vocals only" : @"normal";
    BOOL singServer = YTMUSingServerModeEnabled();
    BOOL hapticsServer = YTMUMusicHapticsServerModeEnabled();
    // Same defaults + all-off fallback as the spectral split in
    // MusicHaptics.x, so the report says what the motor actually hears.
    BOOL srcBass = YTMULyricsPreference(@"hapticsSourceBass", YES);
    BOOL srcDrums = YTMULyricsPreference(@"hapticsSourceDrums", YES);
    BOOL srcPiano = YTMULyricsPreference(@"hapticsSourcePiano", NO);
    BOOL srcFallback = !srcBass && !srcDrums && !srcPiano;
    NSArray *providers = self.providerNames.count ? self.providerNames
        : YTMUProviderNamesForVideo(vid);
    NSMutableString *r = [NSMutableString string];
    [r appendFormat:@"=== YTMUlt debug data %@ ===\n", [NSDate date]];
    [r appendFormat:@"build: %@.%@ (%@)\n",
        @YTMU_DBG_STR(TWEAK_VERSION), @YTMU_DBG_STR(TWEAK_BUILD),
        @TWEAK_GIT_COMMIT];
    [r appendFormat:@"videoId: %@ (view=%@ current=%@)\n",
        vid ?: @"(none)", self.videoID ?: @"(none)",
        g_currentVideoID ?: @"(none)"];
    [r appendFormat:@"playbackTime: %.1f loading=%d\n",
        g_currentPlaybackTime, self.isLoading];
    [r appendFormat:@"sing mode: %@ (%ld) debugExtras=%d enabled=%d\n",
        modeName, (long)mode, YTMUSingUnlocked(), mgr.isSingEnabled];
    [r appendFormat:@"stem source: sing=%@ haptics=%@\n",
        singServer ? @"server" : @"local (this iPhone)",
        hapticsServer ? @"server" : @"local (this iPhone)"];
    [r appendFormat:@"stems cached: %d (server stem active=%d)\n",
        vid.length ? YTMUSingServerStemsCached(vid) : NO,
        YTMUSingServerStemActive()];
    [r appendFormat:@"local model: ready=%d loading=%d onDisk=%d\n",
        mgr.isModelReady, mgr.isModelLoading, [mgr hasModelOnDisk]];
    [r appendFormat:@"last sing state: %@ (for %@, busy=%d)\n",
        YTMUSingServerState() ?: @"idle",
        YTMUSingServerStateVideoID() ?: @"(none)", YTMUSingServerBusy()];
    [r appendFormat:@"render tap: active=%d lead=%.3fs streamActive=%d\n",
        YTMUSingRenderActive(), YTMUSingRenderLeadSeconds(),
        YTMUSingStreamIsActive()];
    [r appendFormat:@"haptics: musicHaptics=%d sources bass=%d drums=%d piano=%d%@ tapticActive=%d\n",
        YTMULyricsPreference(@"musicHaptics", NO), srcBass, srcDrums,
        srcPiano, srcFallback ? @" (all off -> bass+drums fallback)" : @"",
        YTMUTapticSpeakerIsActive()];
    [r appendFormat:@"translate off (this song): %d targetLang=%@\n",
        vid.length ? YTMUTranslateOffForSong(vid) : NO,
        YTMUTargetLang() ?: @"(none)"];
    [r appendFormat:@"providers: %@\n",
        providers.count ? [providers componentsJoinedByString:@", "]
                        : @"(none)"];
    [r appendFormat:@"provider current: %@\n",
        self.lastProvider.length ? self.lastProvider : @"(auto/none)"];
    [r appendFormat:@"delay offset: %+.1fs\n",
        vid.length ? YTMULyricsManualOffsetForVideoID(vid) : 0];
    return r;
}

// ••• menu: provider change, delay, retranslate -- rebuilt fresh on
// every open (provider list can never go stale), same pop pattern and
// reentrancy guard as ytmu_providerMenuTapped:.
- (void)ytmu_moreMenuTapped:(UIButton *)sender {
    static BOOL s_moreMenuInFlight = NO;
    if (s_moreMenuInFlight) return;
    if (@available(iOS 14.0, *)) {
        s_moreMenuInFlight = YES;
        __weak typeof(self) weakSelf = self;
        // Provider submenu, current marked.
        NSMutableArray *provActions = [NSMutableArray array];
        for (NSString *name in self.providerNames) {
            UIAction *a = [UIAction actionWithTitle:name image:nil
                identifier:nil handler:^(__kindof UIAction *action) {
                    [weakSelf ytmu_applyProviderNamed:name];
                }];
            a.state = [name isEqualToString:self.lastProvider]
                ? UIMenuElementStateOn : UIMenuElementStateOff;
            [provActions addObject:a];
        }
        [provActions addObject:[UIAction actionWithTitle:@"Auto (reload)"
            image:nil identifier:nil handler:^(__kindof UIAction *action) {
                [weakSelf ytmu_forceReloadLyrics];
            }]];
        NSString *provName = self.lastProvider.length ? self.lastProvider
            : (self.providerButton.currentTitle.length
                   ? self.providerButton.currentTitle : @"Auto");
        UIMenu *provMenu = [UIMenu menuWithTitle:
            [NSString stringWithFormat:@"Provider: %@", provName]
            image:[UIImage systemImageNamed:@"list.bullet"]
            identifier:nil options:0 children:provActions];
        // Delay submenu; keepsMenuPresented (iOS 16+) so repeated
        // ±0.5s steps don't need reopening. Title shows the value at
        // open time.
        double offset = self.videoID.length
            ? YTMULyricsManualOffsetForVideoID(self.videoID) : 0;
        NSMutableArray *delayActions = [NSMutableArray array];
        for (NSNumber *step in @[@-1, @1]) {
            UIAction *a = [UIAction actionWithTitle:
                step.integerValue < 0 ? @"Earlier  −0.5s" : @"Later  +0.5s"
                image:nil identifier:nil
                handler:^(__kindof UIAction *action) {
                    UIButton *b = weakSelf.offsetMinusButton;
                    b.tag = step.integerValue;
                    [weakSelf ytmu_offsetStepTapped:b];
                }];
            if (@available(iOS 16.0, *))
                a.attributes = UIMenuElementAttributesKeepsMenuPresented;
            [delayActions addObject:a];
        }
        UIAction *reset = [UIAction actionWithTitle:@"Reset delay"
            image:nil identifier:nil handler:^(__kindof UIAction *action) {
                if (weakSelf.videoID.length) {
                    YTMULyricsSetOffsetForVideoID(weakSelf.videoID, 0);
                    [weakSelf ytmu_refreshOffsetLabel];
                }
            }];
        if (@available(iOS 16.0, *))
            reset.attributes = UIMenuElementAttributesKeepsMenuPresented;
        [delayActions addObject:reset];
        UIMenu *delayMenu = [UIMenu menuWithTitle:
            [NSString stringWithFormat:@"Delay: %@",
                fabs(offset) < 0.05 ? @"±0.0s"
                    : [NSString stringWithFormat:@"%+.1fs", offset]]
            image:[UIImage systemImageNamed:@"clock"]
            identifier:nil options:0 children:delayActions];
        BOOL translateOff = YTMUTranslateOffForSong(self.videoID);
        UIAction *translateToggle = [UIAction actionWithTitle:@"Translation for this song"
            image:[UIImage systemImageNamed:@"character.bubble"] identifier:nil
            handler:^(__kindof UIAction *action) {
                if (!weakSelf.videoID.length) return;
                BOOL nowOff = !YTMUTranslateOffForSong(weakSelf.videoID);
                YTMUSetTranslateOffForSong(weakSelf.videoID, nowOff);
                [weakSelf.tableView reloadData];
                sendDebugLog([NSString stringWithFormat:
                    @"[MUSIC] translation %@ for %@ (per-song)",
                    nowOff ? @"OFF" : @"ON", weakSelf.videoID]);
            }];
        translateToggle.state = translateOff ? UIMenuElementStateOff : UIMenuElementStateOn;
        UIAction *retranslate = [UIAction actionWithTitle:@"Retranslate"
            image:[UIImage systemImageNamed:@"globe"] identifier:nil
            handler:^(__kindof UIAction *action) {
                [weakSelf ytmu_retranslateTapped:weakSelf.retranslateButton];
            }];
        if (s_retranslateRunning || self.isLoading || !self.videoID.length)
            retranslate.attributes = UIMenuElementAttributesDisabled;
        UIAction *copyDebug = [UIAction actionWithTitle:@"Copy debug data"
            image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil
            handler:^(__kindof UIAction *action) {
                NSString *report = [weakSelf ytmu_debugReportText];
                [UIPasteboard generalPasteboard].string = report;
                sendDebugLog([NSString stringWithFormat:
                    @"[DEBUG] copy debug data\n%@", report]);
            }];
        sender.menu = [UIMenu menuWithTitle:@"" children:
            @[provMenu, delayMenu, translateToggle, retranslate, copyDebug]];
        sender.showsMenuAsPrimaryAction = YES;
        [sender removeTarget:self action:@selector(ytmu_moreMenuTapped:)
            forControlEvents:UIControlEventTouchUpInside];
        [sender sendActionsForControlEvents:UIControlEventTouchUpInside];
        [sender addTarget:self action:@selector(ytmu_moreMenuTapped:)
            forControlEvents:UIControlEventTouchUpInside];
        s_moreMenuInFlight = NO;
    }
}

- (void)ytmu_volumeChanged:(NSNotification *)notif {
    if (!YTMULyricsPreference(@"lyricsFpsMeter", YES)) return;
    id param = notif.userInfo[@"AVSystemController_AudioVolumeNotificationParameter"];
    float vol = -1;
    if ([param isKindOfClass:[NSNumber class]]) vol = [param floatValue];
    else if ([param isKindOfClass:[NSDictionary class]]) {
        id v = ((NSDictionary *)param)[@"Volume"];
        if ([v isKindOfClass:[NSNumber class]]) vol = [v floatValue];
    }
    if (vol < 0) return;
    float prev = self.lastVolume;
    self.lastVolume = vol;
    if (prev >= 0 && vol < prev - 0.001) {
        self.fpsLabel.hidden = !self.fpsLabel.hidden;
        if (!self.fpsLabel.hidden) {
            self.fpsTicks = 0;
            self.fpsWindowStart = CACurrentMediaTime();
            self.fpsLabel.text = @"... fps";
            [self bringSubviewToFront:self.fpsLabel];
        }
        sendDebugLog(@"[FPS] merged readout toggled by volume-down");
    }
}
- (void)ytmu_fpsTick {
    self.fpsTicks++;
    NSTimeInterval now = CACurrentMediaTime();
    if (self.fpsWindowStart == 0) self.fpsWindowStart = now;
    if (now - self.fpsWindowStart >= 1.0) {
        NSInteger fps = (NSInteger)(self.fpsTicks /
                                    MAX(now - self.fpsWindowStart, 0.001));
        self.fpsTicks = 0;
        self.fpsWindowStart = now;
        if (!self.fpsLabel.hidden)
            self.fpsLabel.text = [NSString stringWithFormat:@"%ld/%ld fps",
                (long)fps,
                (long)[UIScreen mainScreen].maximumFramesPerSecond];
    }
}
// Typewriter translation reveal: streamed tline rows type in at
// YTMUTypewriterCPS() chars/sec through the cell's typeMask, same
// mechanism as the controller page (LyricsStream.x category).
- (void)ytmu_typewriterArmRow:(NSInteger)row text:(NSString *)text
                     oldText:(NSString *)oldText {
    double cps = YTMUTypewriterCPS();
    if (cps <= 0 || !text.length) return;
    NSUInteger common = 0;
    NSUInteger limit = MIN(text.length, oldText.length);
    while (common < limit &&
           [text characterAtIndex:common] == [oldText characterAtIndex:common])
        common++;
    if (common >= text.length) return;
    self.typeRows[@(row)] = [@{@"shown": @(common),
                               @"total": @(text.length),
                               @"wall": @(CACurrentMediaTime())} mutableCopy];
}
- (void)ytmu_typewriterStep {
    if (!self.typeRows.count) return;
    double cps = YTMUTypewriterCPS();
    NSTimeInterval now = CACurrentMediaTime();
    for (NSNumber *key in [self.typeRows.allKeys copy]) {
        NSMutableDictionary *state = self.typeRows[key];
        double shown = [state[@"shown"] doubleValue] +
            cps * MAX(0.0, now - [state[@"wall"] doubleValue]);
        state[@"wall"] = @(now);
        double total = [state[@"total"] doubleValue];
        YTMULyricsCell *cell = [self.tableView cellForRowAtIndexPath:
            [NSIndexPath indexPathForRow:key.integerValue inSection:0]];
        if (shown >= total) {
            [cell ytmu_clearType];
            [self.typeRows removeObjectForKey:key];
        } else {
            state[@"shown"] = @(shown);
            [cell ytmu_setTypeFraction:(CGFloat)(shown / MAX(total, 1.0))];
        }
    }
}

#pragma mark - Tick

- (void)ytmu_tick {
    if (self.closing || !self.window) return;
    self.tickCount++;
    // The player layout pass re-asserts its footer row (tag 7360:
    // quote/cast/queue) visible and frontmost on every pass, which
    // resurrects it over the merged page as a second bottom row --
    // two quote icons, two queue icons, cast under the Sing mic.
    // While the merged page is up and not morphing, keep the real
    // native footer hidden (value-changed only); close restores it
    // verbatim from the morph record. Exactly one bottom row set.
    if (self.opened && !self.morphing && self.superview) {
        UIView *footer = [self.superview viewWithTag:7360];
        if (footer && footer != self && !footer.hidden &&
            ![footer isDescendantOfView:self])
            footer.hidden = YES;
    }
    [self ytmu_fpsTick];
    [self ytmu_typewriterStep];
    // External player clear passes recurse into this page and clear
    // plain-UIView fills (seek track/fill/knob, glass pills, scrim)
    // while labels/buttons survive -- the hollow knob ring over an
    // invisible track, bare utility row and washed backdrop. The
    // fills only ever change through ytmu_refreshInk, so a cleared
    // one is foreign damage: re-assert, value-changed only.
    if ((self.tickCount % 30) == 0 && !self.morphing) {
        BOOL cleared = !self.progressKnob.backgroundColor ||
            [self.progressKnob.backgroundColor
                isEqual:[UIColor clearColor]] ||
            !self.progressTrack.backgroundColor ||
            [self.progressTrack.backgroundColor
                isEqual:[UIColor clearColor]] ||
            !self.utilityGlass.backgroundColor ||
            [self.utilityGlass.backgroundColor
                isEqual:[UIColor clearColor]];
        if (cleared) [self ytmu_refreshInk];
        if (!self.darkOverlay.backgroundColor ||
            [self.darkOverlay.backgroundColor
                isEqual:[UIColor clearColor]])
            self.darkOverlay.backgroundColor = YTMUBgOverlayColor(self);
    }
    YTMUUpdateProgressViews(self.progressTrack, self.progressFill,
                            self.progressKnob, self.elapsedLabel,
                            self.totalLabel);
    if ((self.tickCount % 120) == 0) {
        // Lyrics glass switched off under us: the merged page goes
        // away rather than stranding a UI its pref no longer owns.
        if (!YTMULGFeatureEnabled(@"lyricsV2Enabled")) {
            [self ytmu_closeAnimated:YES];
            return;
        }
        if (self.titleLabel.text.length == 0 ||
            self.artistLabel.text.length == 0 ||
            YTMUIsMetadataJunkText(self.titleLabel.text) ||
            YTMUIsMetadataJunkText(self.artistLabel.text))
            [self ytmu_updateMetadata];
        YTMURefreshMergedSingButton(self.singButton, self);
        YTMUSetHiddenIfChanged(self.singButton, NO);
        YTMUSetHiddenIfChanged(self.singGlass, self.singButton.hidden);
        [self ytmu_refreshTapticButton];
        [self ytmu_refreshProviderLabel];
    }
    if (!self.isSynced || self.lyrics.count == 0) return;
    double currentTime = 0;
    NSTimeInterval tickNow = CACurrentMediaTime();
    double rawTime = 0;
    if (g_activePlayer) {
        if ([g_activePlayer respondsToSelector:@selector(currentVideoMediaTime)])
            rawTime = [g_activePlayer currentVideoMediaTime];
        else if ([g_activePlayer respondsToSelector:@selector(currentMediaTime)])
            rawTime = [g_activePlayer currentMediaTime];
    }
    if (rawTime > 0) {
        if (fabs(rawTime - self.clockRawTime) > 0.0005) {
            self.clockRawTime = rawTime;
            self.clockRawWall = tickNow;
        }
        currentTime = (tickNow - self.clockRawWall < 0.2)
            ? self.clockRawTime + (tickNow - self.clockRawWall)
            : self.clockRawTime;
        g_currentPlaybackTime = currentTime;
    } else {
        currentTime = g_currentPlaybackTime;
    }
    if (g_currentVideoID.length) {
        double offset = YTMULyricsOffsetForVideoID(g_currentVideoID);
        if (offset != 0) currentTime += offset;
    }
    if (currentTime <= 0) return;
    double nowMs = currentTime * 1000.0;
    NSIndexSet *newActive = YTMUActiveIndexesAtMs(self.timingTable,
        self.timingCount, (NSInteger)self.lyrics.count, nowMs);
    NSInteger newIndex = (NSInteger)newActive.lastIndex;
    if (newIndex == NSNotFound) newIndex = -1;
    if (newIndex >= 0) self.lastSungRow = newIndex;
    NSInteger ladderAnchor = (newIndex >= 0) ? newIndex : self.lastSungRow;
    NSIndexSet *oldActive = self.activeIndexes ?: [NSIndexSet indexSet];
    NSInteger oldIndex = self.currentIndex;
    if (![newActive isEqualToIndexSet:oldActive]) {
        self.activeIndexes = newActive;
        self.currentIndex = newIndex;
        NSMutableIndexSet *deactivated = [oldActive mutableCopy];
        [deactivated removeIndexes:newActive];
        NSMutableIndexSet *activated = [newActive mutableCopy];
        [activated removeIndexes:oldActive];
        for (NSUInteger i = [deactivated firstIndex]; i != NSNotFound;
             i = [deactivated indexGreaterThanIndex:i]) {
            YTMULyricsCell *oldCell = [self.tableView
                cellForRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)i
                                                        inSection:0]];
            if (oldCell)
                YTMUConfigureLyricCell(oldCell, self.lyrics, (NSInteger)i, NO,
                                       currentTime, self.isSynced, self,
                                       self.tableView);
        }
        for (NSUInteger i = [activated firstIndex]; i != NSNotFound;
             i = [activated indexGreaterThanIndex:i]) {
            YTMULyricsCell *newCell = [self.tableView
                cellForRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)i
                                                        inSection:0]];
            if (!newCell) continue;
            YTMUConfigureLyricCell(newCell, self.lyrics, (NSInteger)i, YES,
                                   currentTime, self.isSynced, self,
                                   self.tableView);
            NSDictionary *nl = self.lyrics[i];
            BOOL wordSynced = [nl[@"wordSynced"] boolValue] &&
                              [(NSArray *)nl[@"parts"] count] > 0;
            if (!wordSynced) YTMUTriggerBeatHaptic();
            if (UIAccessibilityIsReduceMotionEnabled() || wordSynced) {
                [newCell ytmu_fadeHighlightTo:1.0 duration:0.0];
            } else {
                [newCell ytmu_arrivalPop];
            }
        }
        if (newIndex >= 0 && newIndex < (NSInteger)self.lyrics.count &&
            !self.userScrolledLyrics && !self.tableView.isDragging &&
            !self.tableView.isDecelerating && !self.tableView.isTracking) {
            BOOL far = (oldIndex >= 0 && labs(newIndex - oldIndex) > 3);
            YTMUScrollTableToRow(self.tableView, (NSInteger)self.lyrics.count,
                                 newIndex, far);
        }
        if (self.tableView.isTracking || self.tableView.isDragging ||
            self.tableView.isDecelerating) {
            for (UITableViewCell *visible in self.tableView.visibleCells) {
                if ([visible isKindOfClass:[YTMULyricsCell class]])
                    [(YTMULyricsCell *)visible ytmu_setDistanceAlpha:1.0];
            }
        } else {
            for (UITableViewCell *visible in self.tableView.visibleCells) {
                if (![visible isKindOfClass:[YTMULyricsCell class]]) continue;
                NSIndexPath *ip = [self.tableView indexPathForCell:visible];
                if (!ip) continue;
                NSInteger distance = labs((NSInteger)ip.row - ladderAnchor);
                NSInteger step = MIN(distance, YTMUDistanceLadderSteps);
                [(YTMULyricsCell *)visible
                    ytmu_setDistanceAlpha:YTMUDistanceAlphaForStep(step)];
            }
        }
    } else if (newActive.count > 0) {
        for (NSUInteger i = [newActive firstIndex]; i != NSNotFound;
             i = [newActive indexGreaterThanIndex:i]) {
            YTMULyricsCell *cell = [self.tableView
                cellForRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)i
                                                        inSection:0]];
            if (!cell) continue;
            NSDictionary *lyric = self.lyrics[i];
            if (YTMUIsInstrumentalLyric(lyric)) {
                [cell ytmu_tickBreakDotsAtMs:nowMs];
            } else if ([lyric[@"wordSynced"] boolValue] &&
                       [(NSArray *)lyric[@"parts"] count] > 0) {
                YTMUApplyWordColorsToCell(cell, lyric, (NSInteger)i,
                                          currentTime, NO, self);
            } else if (cell.cueLyric) {
                YTMUTickCueForCell(cell, nowMs, self);
            }
        }
    }
}

#pragma mark - Table

- (NSInteger)tableView:(UITableView *)tableView
 numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.lyrics.count;
}

- (CGFloat)tableView:(UITableView *)tableView
heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return UITableViewAutomaticDimension;
}
- (CGFloat)tableView:(UITableView *)tableView
estimatedHeightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return YTMUEstimatedRowHeight(self.lyrics, indexPath.row,
                                  CGRectGetWidth(tableView.bounds));
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    YTMULyricsCell *cell = [tableView
        dequeueReusableCellWithIdentifier:@"YTMULyricsCell"
                             forIndexPath:indexPath];
    double currentTime = g_currentPlaybackTime;
    if (g_activePlayer &&
        [g_activePlayer respondsToSelector:@selector(currentVideoMediaTime)])
        currentTime = [g_activePlayer currentVideoMediaTime];
    if (g_currentVideoID.length) {
        double offset = YTMULyricsOffsetForVideoID(g_currentVideoID);
        if (offset != 0) currentTime += offset;
    }
    BOOL isActive = NO;
    if (self.isSynced && indexPath.row < (NSInteger)self.lyrics.count) {
        isActive = self.activeIndexes.count > 0
            ? [self.activeIndexes containsIndex:(NSUInteger)indexPath.row]
            : (indexPath.row == self.currentIndex);
    }
    YTMUConfigureLyricCell(cell, self.lyrics, indexPath.row, isActive,
                           currentTime, self.isSynced, self, self.tableView);
    return cell;
}

- (void)tableView:(UITableView *)tableView
didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (!self.isSynced) return;
    if (indexPath.row >= (NSInteger)self.lyrics.count) return;
    NSDictionary *lyric = self.lyrics[indexPath.row];
    NSNumber *time = lyric[@"time"];
    double seekBase = time ? [time doubleValue] : -1;
    if (seekBase < 0) seekBase = [lyric[@"startTimeMs"] doubleValue] / 1000.0;
    if (seekBase < 0) return;
    double seekTime = seekBase;
    if (g_currentVideoID.length) {
        double offset = YTMULyricsOffsetForVideoID(g_currentVideoID);
        if (offset != 0) seekTime -= offset;
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:@"YTMUSeekToTime"
                                                        object:@(seekTime)];
    NSIndexSet *oldActive = self.activeIndexes ?: [NSIndexSet indexSet];
    self.currentIndex = indexPath.row;
    g_currentPlaybackTime = seekTime;
    self.clockRawTime = seekTime;
    self.clockRawWall = CACurrentMediaTime();
    double nowMs = seekTime * 1000.0;
    if (g_currentVideoID.length)
        nowMs += YTMULyricsOffsetForVideoID(g_currentVideoID) * 1000.0;
    NSIndexSet *newActive = YTMUActiveIndexesAtMs(self.timingTable,
        self.timingCount, (NSInteger)self.lyrics.count, nowMs);
    if (newActive.count == 0)
        newActive = [NSIndexSet indexSetWithIndex:(NSUInteger)indexPath.row];
    self.activeIndexes = newActive;
    NSMutableIndexSet *deactivated = [oldActive mutableCopy];
    [deactivated removeIndexes:newActive];
    for (NSUInteger i = [deactivated firstIndex]; i != NSNotFound;
         i = [deactivated indexGreaterThanIndex:i]) {
        YTMULyricsCell *oldCell = [self.tableView
            cellForRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)i
                                                    inSection:0]];
        if (oldCell)
            YTMUConfigureLyricCell(oldCell, self.lyrics, (NSInteger)i, NO,
                                   g_currentPlaybackTime, self.isSynced, self,
                                   self.tableView);
    }
    for (NSUInteger i = [newActive firstIndex]; i != NSNotFound;
         i = [newActive indexGreaterThanIndex:i]) {
        YTMULyricsCell *newCell = [self.tableView
            cellForRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)i
                                                    inSection:0]];
        if (!newCell) continue;
        YTMUConfigureLyricCell(newCell, self.lyrics, (NSInteger)i, YES,
                               g_currentPlaybackTime, self.isSynced, self,
                               self.tableView);
        NSDictionary *target = self.lyrics[indexPath.row];
        BOOL targetWbw = [target[@"wordSynced"] boolValue] &&
                         [(NSArray *)target[@"parts"] count] > 0;
        if (targetWbw || UIAccessibilityIsReduceMotionEnabled())
            [newCell ytmu_fadeHighlightTo:1.0 duration:0.0];
        else
            [newCell ytmu_beginHighlightArrivalWithDuration:
                YTMUHighlightFadeInDuration];
    }
    for (UITableViewCell *visible in self.tableView.visibleCells) {
        if (![visible isKindOfClass:[YTMULyricsCell class]]) continue;
        NSIndexPath *ip = [self.tableView indexPathForCell:visible];
        if (!ip) continue;
        NSInteger distance = labs((NSInteger)ip.row - (NSInteger)indexPath.row);
        NSInteger step = MIN(distance, YTMUDistanceLadderSteps);
        [(YTMULyricsCell *)visible ytmu_setDistanceAlpha:YTMUDistanceAlphaForStep(step)];
    }
    self.userScrolledLyrics = NO;
    YTMUScrollTableToRow(self.tableView, (NSInteger)self.lyrics.count,
                         indexPath.row, YES);
}

- (void)ytmu_endUserScrollLock {
    if (!self.userScrolledLyrics) return;
    self.userScrolledLyrics = NO;
    YTMUScrollTableToRow(self.tableView, (NSInteger)self.lyrics.count,
                         self.currentIndex, YES);
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    // Keep the bottom fade mask pinned to the visible bounds: a
    // scroll view's layer bounds origin is its contentOffset, so an
    // unpinned mask would scroll away with the content.
    if (scrollView == self.tableView &&
        !CGRectEqualToRect(self.tableFadeMask.frame, scrollView.bounds)) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.tableFadeMask.frame = scrollView.bounds;
        [CATransaction commit];
    }
}
- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    if (scrollView != self.tableView) return;
    self.userScrolledLyrics = YES;
    for (UITableViewCell *visible in self.tableView.visibleCells) {
        if ([visible isKindOfClass:[YTMULyricsCell class]])
            [(YTMULyricsCell *)visible ytmu_setDistanceAlpha:1.0];
    }
}

- (NSString *)wbwDisplayTextForLyric:(NSDictionary *)lyric
                              ranges:(NSArray **)outRanges {
    return YTMUWBWDisplayText(lyric, outRanges);
}

@end


// Private selectors used across the controller
@interface YTMULyricsViewController (LandscapePrivate)
- (void)ytmu_assertOnTop;
- (void)ytmu_collapseHostingPanel;
- (void)ytmu_restoreHostingPanelChrome;
- (void)ytmu_collapseRevealedNativeLyrics;
- (UIViewController *)ytmu_resolveHostingPanel;
- (BOOL)ytmu_tryCollapseTarget:(id)target;
- (void)ytmu_closeFullscreenWithReason:(NSString *)reason;
- (void)ytmu_enforceFullscreenAutoOpen;
- (void)ytmu_settingsChanged:(NSNotification *)note;
- (void)ytmu_applyHeaderButtonsForLandscape:(BOOL)landscape;
- (void)ytmu_requestArtworkOnce:(NSString *)videoID;
- (NSString *)ytmu_artworkTargetVideoID;
- (void)ytmu_refreshChromeInk;
- (void)ytmu_applySeekColors;
- (void)ytmu_resolveProviderIndexSaved:(NSString *)saved;
- (void)ytmu_applyProviderAtIndex:(NSInteger)idx;
- (void)ytmu_stepProvider:(UIButton *)sender;
- (NSString *)ytmu_currentTier;
- (UIMenu *)ytmu_providerMenu;
- (void)ytmu_refreshProviderSwitcher;
- (void)ytmu_setProbing:(BOOL)probing;
- (void)ytmu_scrollToRow:(NSInteger)row instant:(BOOL)instant;
// The cue (`bg`) runs its own mask, its own rect cache and its own cursor, so it
// is a separate method rather than more of the vocal line's.
// -ytmu_tickCueForCell:nowMs: is the entry every caller uses; the second is its
// body, and it takes the cursor the tick already resolved.
- (void)ytmu_tickCueForCell:(YTMULyricsCell *)cell nowMs:(double)nowMs;
- (void)ytmu_applyCueWipeToCell:(YTMULyricsCell *)cell
                        nowMs:(double)nowMs
                      cueWord:(NSInteger)cueWord
                      cueFrac:(double)cueFrac;
// The measured type-size fit. Declared here because -viewDidLayoutSubviews calls
// the re-fit, and -updateLyrics: calls the fit itself.
- (CGFloat)ytmu_fitFontSizeForLines:(NSArray *)lyrics rowWidth:(CGFloat)rowWidth;
- (CGFloat)ytmu_lyricRowWidth;
- (void)ytmu_refitFontSizeForCurrentWidth;
- (void)ytmu_retranslateTapped:(UIButton *)sender;
- (void)ytmu_endRetranslate:(BOOL)ok;
- (BOOL)ytmuIsInstrumentalLyric:(NSDictionary *)lyric;
- (void)ytmu_probeArtworkBrightness:(UIImage *)img;
- (void)ytmu_applySongTint:(UIImage *)img;
- (void)ytmu_refreshBgDerivedInk;
- (void)ytmu_applyArtworkImage:(UIImage *)img forVideoID:(NSString *)videoID;
- (void)ytmu_updateLandscapeMetadata;
- (void)ytmu_updateLandscapeMetadataFromNowPlayingLabels;
- (void)ytmu_collectNowPlayingLabelsIn:(UIView *)view depth:(NSInteger)depth out:(NSMutableArray *)out;
- (void)ytmu_updateLandscapeProgress;
- (void)ytmu_landscapePrev:(UIButton *)sender;
- (void)ytmu_landscapeNext:(UIButton *)sender;
- (void)ytmu_landscapePlayPause:(UIButton *)sender;
- (void)ytmu_setLandscapePlaying:(BOOL)playing;
- (void)ytmu_setLandscapeTransportIcons;
- (BOOL)ytmu_tryTapPlayPauseIn:(UIView *)view depth:(NSInteger)depth;
- (void)ytmu_applyLandscapeTheme;
- (NSString *)ytmu_formatTime:(CGFloat)seconds;
- (void)ytmu_toolbarReload:(UIButton *)sender;
- (void)ytmu_mergedQueueTap:(UIButton *)sender;
- (void)ytmu_mergedLyricsTap:(UIButton *)sender;
- (void)ytmu_headerMenu:(UIButton *)sender;
- (void)ytmu_toggleTapticStream:(UIButton *)sender;
- (void)ytmu_toggleSingStream:(UIButton *)sender;
- (UIButton *)ytmu_streamButtonWithImage:(NSString *)imageName action:(SEL)action;
- (void)ytmu_refreshStreamButtons;
- (void)ytmu_openProviderMenuFromView:(UIView *)sender;
- (void)ytmu_beginProviderProbeWithJWT:(NSString *)jwt fromView:(UIView *)sender;
- (void)ytmu_pollProviderJob:(NSTimer *)timer;
- (void)ytmu_stopProviderPoll;
- (void)ytmu_showProviderMenu:(NSArray *)candidates saved:(NSString *)saved fromView:(UIView *)sender;
- (void)ytmu_selectProvider:(NSString *)provider;
- (void)ytmu_postJSON:(NSString *)path body:(NSDictionary *)body completion:(void (^)(NSDictionary *json, NSError *error))completion;
- (void)ytmu_getJSON:(NSString *)path completion:(void (^)(NSDictionary *json, NSError *error))completion;
- (NSString *)ytmu_cleanVideoTitle:(NSString *)raw;
- (void)ytmu_requestSongMetaForVideo:(NSString *)videoID;
- (void)ytmu_wireStepperPress:(UIButton *)button;
- (void)ytmu_stepperPressIn:(UIButton *)button;
- (void)ytmu_stepperPressOut:(UIButton *)button;
- (void)ytmu_applyProviderMeta:(NSDictionary *)dict forVideoID:(NSString *)videoID;
- (void)ytmu_loadProviderMetaForVideo:(NSString *)videoID;
- (void)ytmu_loadProviderLyricsForVideo:(NSString *)videoID;
- (void)ytmu_startFullFetchForVideoID:(NSString *)videoID force:(BOOL)force from:(NSString *)from;
@end



BOOL YTMUIsInterfaceLandscape(void) {
    UIInterfaceOrientation o = UIInterfaceOrientationUnknown;
    if (@available(iOS 13.0, *)) {
        UIWindow *win = [UIApplication sharedApplication].keyWindow;
        if (!win) {
            for (UIWindow *w in [UIApplication sharedApplication].windows) {
                if (w.isKeyWindow || w.rootViewController) { win = w; break; }
            }
        }
        o = win.windowScene.interfaceOrientation;
    }
    if (o != UIInterfaceOrientationUnknown) {
        return UIInterfaceOrientationIsLandscape(o);
    }
    if (@available(iOS 13.0, *)) {
        UIWindowScene *scene = (UIWindowScene *)[UIApplication sharedApplication].connectedScenes.anyObject;
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            return UIInterfaceOrientationIsLandscape(scene.interfaceOrientation);
        }
    }
    CGSize s = [UIScreen mainScreen].bounds.size;
    return s.width > s.height;
}

// "This instance was closed and must stay closed." Latched by the
// rotate-to-portrait close and by the auto-open switch going off while the
// panel is up, and consulted by every path that can bring the view back:
// updateLyrics: un-hides on any payload, and YTMULyricsDidLoad is a
// PROCESS-WIDE notification filtered only by video id, so a sibling
// instance's fetch used to resurrect a panel the user had just dismissed.
// Per-instance on purpose (associated object, not a file static) for the same
// reason as the other keys above: the modal and the embedded panel are
// frequently alive at the same time.
static BOOL YTMUIsClosedByRotation(id target) {
    if (!target) return NO;
    return [objc_getAssociatedObject(target, &s_ytmuClosedByRotationKey) boolValue];
}
static void YTMUSetClosedByRotation(id target, BOOL closed) {
    if (!target) return;
    objc_setAssociatedObject(target, &s_ytmuClosedByRotationKey, @(closed), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// Orientation generation. Every orientation DECISION bumps it, and the two
// self-rescheduling retry chains (the landscape open chain and the post-tap
// fallback present) carry the value they were armed with: a decision that
// lands while a chain is mid-flight invalidates it instead of racing it.
// Without this, a chain armed for a landscape that is being rotated away still
// gets ~2.75s of retries to present behind the close.
static NSUInteger s_ytmuOrientationGeneration = 0;
static NSUInteger YTMUBumpOrientationGeneration(void) {
    return ++s_ytmuOrientationGeneration;
}
static NSUInteger YTMUCurrentOrientationGeneration(void) {
    return s_ytmuOrientationGeneration;
}

// The landscape fullscreen is a feature with a switch, not a behaviour: a
// missing key means ON, so an install that predates the settings row keeps
// auto-opening exactly as before.
static BOOL YTMULandscapeAutoOpenEnabled(void) {
    return YTMULyricsPreference(@"lyricsFullscreenAutoOpen", YES);
}

// True when `view` really lives inside `ancestor`'s view hierarchy. The
// nextResponder walk answers the NEAREST controller, so the collapse path
// needs this before it acts on a host: a controller that merely sits above us
// in the responder chain owns something else entirely.
static BOOL YTMUViewIsInsideView(UIView *view, UIView *ancestor) {
    if (!view || !ancestor) return NO;
    for (UIView *v = view; v; v = v.superview) {
        if (v == ancestor) return YES;
    }
    return NO;
}

// The tag-9999 view (our embedded lyrics) if one is really on screen. The
// close path uses it as the "is a lyrics-shaped view still up" test, which is
// what isLyricsViewVisibleOnScreen() answers but hands back the view itself.
static UIView *YTMULyricsTaggedViewOnScreen(void) {
    UIWindow *win = [UIApplication sharedApplication].keyWindow;
    if (!win) {
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if (w.isKeyWindow || w.rootViewController) { win = w; break; }
        }
    }
    if (!win) return nil;
    UIView *tagged = [win viewWithTag:9999];
    if (!tagged || tagged.hidden || tagged.alpha < 0.05 || !tagged.window) return nil;
    CGRect screenBounds = [UIScreen mainScreen].bounds;
    CGRect r = [tagged convertRect:tagged.bounds toView:nil];
    CGRect isect = CGRectIntersection(screenBounds, r);
    if (!(isect.size.width > 50 && isect.size.height > 100)) return nil;
    return tagged;
}

@implementation YTMULyricsViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.currentIndex = -1;
    self.activeIndexes = nil;
    self.suppressWordSeekRow = -1;
    self.view.backgroundColor = YTMUBgBaseColor(self.view);

    self.artworkImageView = [[UIImageView alloc] initWithFrame:self.view.bounds];
    self.artworkImageView.contentMode = UIViewContentModeScaleAspectFill;
    self.artworkImageView.clipsToBounds = YES;
    self.artworkImageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view insertSubview:self.artworkImageView atIndex:0];

    UIBlurEffect *blurEffect = [UIBlurEffect effectWithStyle:YTMUBgBlurStyle(self.view)];
    self.blurView = [[UIVisualEffectView alloc] initWithEffect:blurEffect];
    self.blurView.frame = self.view.bounds;
    self.blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view insertSubview:self.blurView aboveSubview:self.artworkImageView];

    self.darkOverlay = [[UIView alloc] initWithFrame:self.view.bounds];
    // Dim the ambient blur for contrast; keyed on background brightness so
    // bright covers get the lighter wash and dark covers the heavier one.
    // Snapshot: refreshed with the bucket in ytmu_refreshBgDerivedInk.
    self.darkOverlay.backgroundColor = YTMUBgOverlayColor(self.view);
    self.darkOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view insertSubview:self.darkOverlay aboveSubview:self.blurView];

    self.tableView = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStylePlain];
    self.tableView.clipsToBounds = YES;
    self.tableView.delegate = self;
    self.tableView.dataSource = self;
    self.tableView.backgroundColor = [UIColor clearColor];
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.tableView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.tableView.showsVerticalScrollIndicator = NO;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 85.0;
    // "Tap again to follow": the reader's way back after scrolling away from the
    // sung line. On the table and not on the cells so it fires anywhere, and with
    // cancelsTouchesInView off so a word tap still seeks underneath it.
    UITapGestureRecognizer *refocus = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(ytmu_endUserScrollLock)];
    refocus.cancelsTouchesInView = NO;
    [self.tableView addGestureRecognizer:refocus];
    self.tableView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.tableView.contentInset = UIEdgeInsetsMake(40, 0, 350, 0);
    [self.tableView registerClass:[YTMULyricsCell class] forCellReuseIdentifier:@"YTMULyricsCell"];

    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 54)];
    header.autoresizingMask = UIViewAutoresizingFlexibleWidth;

    UILabel *statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 10, self.view.bounds.size.width, 36)];
    statusLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    statusLabel.textColor = YTMULyricInk(0.7, 0.75, self.view);
    statusLabel.textAlignment = NSTextAlignmentCenter;
    statusLabel.font = [UIFont systemFontOfSize:14];
    statusLabel.tag = 8888;
    [header addSubview:statusLabel];

    // Header action button: an icon that opens the actions menu
    // (provider list with live probing state, reload, close).
    UIButton *menuBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    menuBtn.frame = CGRectMake(self.view.bounds.size.width - 52, 10, 36, 36);
    menuBtn.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    menuBtn.tintColor = YTMULyricInk(0.9, 0.9, self.view);
    if (@available(iOS 13.0, *)) {
        UIImage *menuImg = [UIImage systemImageNamed:@"list.bullet"];
        if (menuImg) {
            [menuBtn setImage:menuImg forState:UIControlStateNormal];
            [menuBtn setTitle:@"" forState:UIControlStateNormal];
        } else {
            [menuBtn setTitle:@"..." forState:UIControlStateNormal];
            [menuBtn setTitleColor:YTMULyricInk(0.9, 0.9, self.view) forState:UIControlStateNormal];
        }
    } else {
        [menuBtn setTitle:@"..." forState:UIControlStateNormal];
        [menuBtn setTitleColor:YTMULyricInk(0.9, 0.9, self.view) forState:UIControlStateNormal];
    }
    menuBtn.backgroundColor = YTMULyricFill(self.view);
    menuBtn.layer.cornerRadius = 18;
    [menuBtn addTarget:self action:@selector(ytmu_headerMenu:) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:menuBtn];
    self.headerMenuButton = menuBtn;

    // Two independent stream toggles. Taptic drives the motor from a second
    // copy of the song; Sing only prepares a second copy for the separator
    // and never switches on the unfinished feature.
    self.tapticStreamButton = [self ytmu_streamButtonWithImage:@"waveform"
                                                        action:@selector(ytmu_toggleTapticStream:)];
    self.tapticStreamButton.frame = CGRectMake(self.view.bounds.size.width - 94, 10, 36, 36);
    [header addSubview:self.tapticStreamButton];
    self.singStreamButton = [self ytmu_streamButtonWithImage:@"mic"
                                                     action:@selector(ytmu_toggleSingStream:)];
    self.singStreamButton.frame = CGRectMake(self.view.bounds.size.width - 136, 10, 36, 36);
    [header addSubview:self.singStreamButton];

    if (self.isModal || self.presentingViewController) {
        UIButton *closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        closeBtn.tag = YTMUHeaderCloseTag;
        closeBtn.accessibilityLabel = @"Close lyrics";
        closeBtn.frame = CGRectMake(16, 10, 36, 36);
        [closeBtn setTitle:@"X" forState:UIControlStateNormal];
        [closeBtn setTitleColor:YTMULyricInk(1.0, 1.0, self.view) forState:UIControlStateNormal];
        closeBtn.titleLabel.font = [UIFont boldSystemFontOfSize:18];
        closeBtn.backgroundColor = YTMULyricFill(self.view);
        closeBtn.layer.cornerRadius = 18;
        [closeBtn addTarget:self action:@selector(dismissModal) forControlEvents:UIControlEventTouchUpInside];
        [header addSubview:closeBtn];
    }

    // Offset controls are hidden from the header UI (per-song offset still
    // applies internally via YTMULyricsOffsetForVideoID when set).
    self.offsetButton = nil;

    self.tableView.tableHeaderView = header;

    [self.view addSubview:self.tableView];

    // The drag bar, modal portrait sheet only: the landscape fullscreen has
    // its own exit button and the embedded panel rides YouTube's chrome, so a
    // bar there would be drei chrome for one window. The bar is interactive:
    // its pan drives the sheet (dismiss down, expand to large up) -- touches
    // here used to fall through to the table scroll, which is why grabbing
    // the bar did nothing.
    if (self.isModal && self.modalPresentationStyle != UIModalPresentationFullScreen) {
        UIView *grabber = [[UIView alloc] initWithFrame:CGRectZero];
        grabber.tag = YTMUGrabberTag;
        grabber.backgroundColor = YTMULyricFill(self.view);
        grabber.layer.cornerRadius = 5.0;
        grabber.userInteractionEnabled = YES;
        UIPanGestureRecognizer *grabberPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(ytmu_grabberPan:)];
        [grabber addGestureRecognizer:grabberPan];
        [self.view addSubview:grabber];
    }

    // --- Landscape split-view: Image-2 style ---
    // No opaque columns: the fullscreen blurred artwork (ambient) shows
    // through everywhere, the album floats as a rounded card with shadow,
    // and lyrics sit directly on the blur. Light/dark follows the OS via
    // the adaptive inks and ytmu_applyLandscapeTheme (blur style swap).
    self.landscapeArtPanel = [[UIView alloc] initWithFrame:CGRectZero];
    self.landscapeArtPanel.backgroundColor = [UIColor clearColor];
    self.landscapeArtPanel.clipsToBounds = NO;
    self.landscapeArtPanel.hidden = YES;
    self.landscapeArtPanel.userInteractionEnabled = YES;
    [self.view addSubview:self.landscapeArtPanel];

    self.landscapeArtImageView = [[UIImageView alloc] initWithFrame:CGRectZero];
    self.landscapeArtImageView.contentMode = UIViewContentModeScaleAspectFill;
    self.landscapeArtImageView.clipsToBounds = YES;
    self.landscapeArtImageView.backgroundColor = YTMULyricFill(self.view);
    self.landscapeArtImageView.userInteractionEnabled = NO;
    self.landscapeArtImageView.layer.cornerRadius = 10;
    self.landscapeArtImageView.layer.masksToBounds = YES;
    [self.landscapeArtPanel addSubview:self.landscapeArtImageView];

    // Right panel is unused in the Image-2 layout (lyrics float on the
    // ambient blur); kept hidden so no seam can appear.
    self.landscapeRightPanel = [[UIView alloc] initWithFrame:CGRectZero];
    self.landscapeRightPanel.backgroundColor = [UIColor clearColor];
    self.landscapeRightPanel.hidden = YES;
    self.landscapeRightPanel.userInteractionEnabled = NO;

    // Landscape left column container: transparent, holds title, artist,
    // progress + times, and the minimal transport row.
    self.landscapeInfoPanel = [[UIView alloc] initWithFrame:CGRectZero];
    self.landscapeInfoPanel.backgroundColor = [UIColor clearColor];
    self.landscapeInfoPanel.hidden = YES;
    self.landscapeInfoPanel.layer.cornerRadius = 0;
    self.landscapeInfoPanel.layer.masksToBounds = NO;
    self.landscapeInfoPanel.userInteractionEnabled = YES;
    [self.landscapeArtPanel addSubview:self.landscapeInfoPanel];

    self.landscapeTitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.landscapeTitleLabel.font = [UIFont boldSystemFontOfSize:15];
    self.landscapeTitleLabel.textColor = YTMULyricInk(1.0, 1.0, self.view);
    self.landscapeTitleLabel.numberOfLines = 1;
    self.landscapeTitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.landscapeInfoPanel addSubview:self.landscapeTitleLabel];

    self.landscapeArtistLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.landscapeArtistLabel.font = [UIFont systemFontOfSize:12];
    self.landscapeArtistLabel.textColor = YTMULyricInk(0.6, 0.6, self.view);
    self.landscapeArtistLabel.numberOfLines = 1;
    self.landscapeArtistLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.landscapeInfoPanel addSubview:self.landscapeArtistLabel];

    self.landscapeProgressTrack = [[UIView alloc] initWithFrame:CGRectZero];
    self.landscapeProgressTrack.backgroundColor = YTMULyricInk(0.3, 0.25, self.view);
    self.landscapeProgressTrack.layer.cornerRadius = kYTMUSeekTrackHeight * 0.5;
    self.landscapeProgressTrack.layer.masksToBounds = YES;
    [self.landscapeInfoPanel addSubview:self.landscapeProgressTrack];

    self.landscapeProgressFill = [[UIView alloc] initWithFrame:CGRectZero];
    self.landscapeProgressFill.backgroundColor = YTMUChromeAccent(0.3, self.view);
    self.landscapeProgressFill.layer.cornerRadius = kYTMUSeekTrackHeight * 0.5;
    self.landscapeProgressFill.layer.masksToBounds = YES;
    [self.landscapeProgressTrack addSubview:self.landscapeProgressFill];

    self.landscapeProgressKnob = [[UIView alloc] initWithFrame:CGRectZero];
    self.landscapeProgressKnob.backgroundColor = YTMUChromeAccent(0.3, self.view);
    self.landscapeProgressKnob.layer.cornerRadius = kYTMUSeekKnobSize * 0.5;
    self.landscapeProgressKnob.layer.masksToBounds = YES;
    self.landscapeProgressKnob.userInteractionEnabled = NO;
    [self.landscapeInfoPanel addSubview:self.landscapeProgressKnob];

    self.landscapeElapsedLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.landscapeElapsedLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.landscapeElapsedLabel.textColor = YTMUChromeAccent(0.55, self.view);
    self.landscapeElapsedLabel.text = @"0:00";
    [self.landscapeInfoPanel addSubview:self.landscapeElapsedLabel];

    self.landscapeTotalLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.landscapeTotalLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.landscapeTotalLabel.textColor = YTMULyricInk(0.75, 0.7, self.view);
    self.landscapeTotalLabel.textAlignment = NSTextAlignmentRight;
    self.landscapeTotalLabel.text = @"0:00";
    [self.landscapeInfoPanel addSubview:self.landscapeTotalLabel];

    // Minimal icon transport (Image-2): plain prev/next glyphs, play/pause
    // as a filled circle. Colors follow the OS theme via the icon setters.
    self.landscapePrevButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.landscapePrevButton.tintColor = YTMULyricInk(0.9, 0.9, self.view);
    self.landscapePrevButton.backgroundColor = [UIColor clearColor];
    self.landscapePrevButton.tag = 7101;
    self.landscapePrevButton.accessibilityLabel = @"Previous track";
    self.landscapePrevButton.userInteractionEnabled = YES;
    self.landscapePrevButton.exclusiveTouch = NO;
    [self.landscapePrevButton addTarget:self action:@selector(ytmu_landscapePrev:) forControlEvents:UIControlEventTouchUpInside];
    [self.landscapeInfoPanel addSubview:self.landscapePrevButton];

    self.landscapePlayButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.landscapePlayButton.tintColor = YTMULyricInk(1.0, 1.0, self.view);
    self.landscapePlayButton.backgroundColor = YTMULyricInk(1.0, 0.9, self.view);
    self.landscapePlayButton.layer.masksToBounds = YES;
    self.landscapePlayButton.tag = 7102;
    self.landscapePlayButton.accessibilityLabel = @"Play or pause";
    self.landscapePlayButton.userInteractionEnabled = YES;
    self.landscapePlayButton.exclusiveTouch = NO;
    [self.landscapePlayButton addTarget:self action:@selector(ytmu_landscapePlayPause:) forControlEvents:UIControlEventTouchUpInside];
    [self.landscapeInfoPanel addSubview:self.landscapePlayButton];

    self.landscapeNextButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.landscapeNextButton.tintColor = YTMULyricInk(0.9, 0.9, self.view);
    self.landscapeNextButton.backgroundColor = [UIColor clearColor];
    self.landscapeNextButton.layer.cornerRadius = 18;
    self.landscapeNextButton.tag = 7103;
    self.landscapeNextButton.accessibilityLabel = @"Next track";
    self.landscapeNextButton.userInteractionEnabled = YES;
    self.landscapeNextButton.exclusiveTouch = NO;
    [self.landscapeNextButton addTarget:self action:@selector(ytmu_landscapeNext:) forControlEvents:UIControlEventTouchUpInside];
    [self.landscapeInfoPanel addSubview:self.landscapeNextButton];
    self.landscapeIsPlaying = YES;
    [self ytmu_setLandscapeTransportIcons];

    // Merged portrait bottom row (Apple Music reference): system volume
    // slider plus lyric-mode and queue buttons, all children of the info
    // panel so the portrait pass frames them in panel-local coordinates.
    // The volume view is the system one (same control the full player
    // hook uses); rotation button is a no-op anchor that only appears in
    // merged portrait so the row reads like the reference.
    self.mergedQueueButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.mergedQueueButton.tintColor = YTMULyricInk(0.9, 0.9, self.view);
    if (@available(iOS 13.0, *)) {
        UIImage *qImg = [UIImage systemImageNamed:@"list.bullet"];
        if (qImg) [self.mergedQueueButton setImage:qImg forState:UIControlStateNormal];
    }
    if (!self.mergedQueueButton.currentImage) {
        [self.mergedQueueButton setTitle:@"≡" forState:UIControlStateNormal];
        [self.mergedQueueButton setTitleColor:YTMULyricInk(0.9, 0.9, self.view) forState:UIControlStateNormal];
    }
    self.mergedQueueButton.accessibilityLabel = @"Up next";
    self.mergedQueueButton.hidden = YES;
    [self.mergedQueueButton addTarget:self action:@selector(ytmu_mergedQueueTap:) forControlEvents:UIControlEventTouchUpInside];
    [self.landscapeInfoPanel addSubview:self.mergedQueueButton];

    self.mergedLyricButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.mergedLyricButton.tintColor = YTMULyricInk(0.9, 0.9, self.view);
    if (@available(iOS 13.0, *)) {
        UIImage *lImg = [UIImage systemImageNamed:@"quote.bubble"];
        if (lImg) [self.mergedLyricButton setImage:lImg forState:UIControlStateNormal];
    }
    if (!self.mergedLyricButton.currentImage) {
        [self.mergedLyricButton setTitle:@"♪" forState:UIControlStateNormal];
        [self.mergedLyricButton setTitleColor:YTMULyricInk(0.9, 0.9, self.view) forState:UIControlStateNormal];
    }
    self.mergedLyricButton.accessibilityLabel = @"Lyrics";
    self.mergedLyricButton.hidden = YES;
    [self.mergedLyricButton addTarget:self action:@selector(ytmu_mergedLyricsTap:) forControlEvents:UIControlEventTouchUpInside];
    [self.landscapeInfoPanel addSubview:self.mergedLyricButton];

    // Sing, centre of the merged bottom row (the Apple Music spot; the
    // row was lyric-left / queue-right with a hole in the middle, and
    // the only Sing control lived in the table header the merged page
    // hides). Still dark until the Debug unlock, like every Sing
    // surface; the layout pass re-checks the unlock each time.
    self.mergedSingButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.mergedSingButton.tintColor = YTMULyricInk(0.9, 0.9, self.view);
    if (@available(iOS 13.0, *)) {
        UIImage *sImg = [UIImage systemImageNamed:@"mic"];
        if (sImg) [self.mergedSingButton setImage:sImg forState:UIControlStateNormal];
    }
    if (!self.mergedSingButton.currentImage) {
        [self.mergedSingButton setTitle:@"Sing" forState:UIControlStateNormal];
        [self.mergedSingButton setTitleColor:YTMULyricInk(0.9, 0.9, self.view) forState:UIControlStateNormal];
    }
    self.mergedSingButton.accessibilityLabel = @"Sing: Normal";
    self.mergedSingButton.layer.cornerRadius = 22;
    // Mode badge (伴奏 / 人聲) under the glyph, shown only for a stem mode;
    // ytmu_refreshStreamButtons owns its text/visibility, the merged layout
    // pass owns its frame. A tag, not a property: this row's views are
    // already framed by tag lookup elsewhere in the panel.
    UILabel *singBadge = [[UILabel alloc] initWithFrame:CGRectMake(0, 31, 44, 11)];
    singBadge.tag = kYTMUMergedSingBadgeTag;
    singBadge.font = [UIFont systemFontOfSize:9 weight:UIFontWeightSemibold];
    singBadge.textAlignment = NSTextAlignmentCenter;
    singBadge.userInteractionEnabled = NO;
    singBadge.hidden = YES;
    [self.mergedSingButton addSubview:singBadge];
    self.mergedSingButton.hidden = YES;
    [self.mergedSingButton addTarget:self action:@selector(ytmu_mergedSingTap:) forControlEvents:UIControlEventTouchUpInside];
    [self.landscapeInfoPanel addSubview:self.mergedSingButton];

    self.mergedVolumeView = [[MPVolumeView alloc] initWithFrame:CGRectZero];
    self.mergedVolumeView.showsVolumeSlider = YES;
    self.mergedVolumeView.showsRouteButton = NO;
    self.mergedVolumeView.hidden = YES;
    [self.landscapeInfoPanel addSubview:self.mergedVolumeView];

    // Speaker glyphs flanking the volume slider (Apple Music row): without
    // them the bare track read as a second seek bar. Framed/tinted by the
    // merged layout pass, hidden with the slider everywhere else.
    if (@available(iOS 13.0, *)) {
        NSArray<NSString *> *iconNames = @[@"speaker.fill", @"speaker.wave.3.fill"];
        NSInteger iconTags[2] = {kYTMUMergedVolumeLowIconTag, kYTMUMergedVolumeHighIconTag};
        CGFloat iconSizes[2] = {12, 14};
        for (int i = 0; i < 2; i++) {
            UIImageSymbolConfiguration *cfg =
                [UIImageSymbolConfiguration configurationWithPointSize:iconSizes[i]
                                                                weight:UIImageSymbolWeightMedium];
            UIImage *img = [[UIImage systemImageNamed:iconNames[i]]
                            imageWithConfiguration:cfg];
            if (!img) continue;
            UIImageView *icon = [[UIImageView alloc] initWithImage:img];
            icon.tag = iconTags[i];
            icon.contentMode = UIViewContentModeCenter;
            icon.tintColor = [YTMULyricInk(1.0, 1.0, self.view) colorWithAlphaComponent:0.5];
            icon.userInteractionEnabled = NO;
            icon.hidden = YES;
            [self.landscapeInfoPanel addSubview:icon];
        }
    }

    // Exit: top-right icon button (xmark symbol, "X" text fallback)
    self.landscapeExitButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.landscapeExitButton.tintColor = YTMULyricInk(0.9, 0.9, self.view);
    if (@available(iOS 13.0, *)) {
        UIImage *xmark = [UIImage systemImageNamed:@"xmark"];
        if (xmark) {
            [self.landscapeExitButton setImage:xmark forState:UIControlStateNormal];
            [self.landscapeExitButton setTitle:@"" forState:UIControlStateNormal];
        } else {
            [self.landscapeExitButton setTitle:@"X" forState:UIControlStateNormal];
            [self.landscapeExitButton setTitleColor:YTMULyricInk(0.9, 0.9, self.view) forState:UIControlStateNormal];
            self.landscapeExitButton.titleLabel.font = [UIFont boldSystemFontOfSize:14];
        }
    } else {
        [self.landscapeExitButton setTitle:@"X" forState:UIControlStateNormal];
        [self.landscapeExitButton setTitleColor:YTMULyricInk(0.9, 0.9, self.view) forState:UIControlStateNormal];
        self.landscapeExitButton.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    }
    self.landscapeExitButton.backgroundColor = YTMULyricFill(self.view);
    self.landscapeExitButton.layer.cornerRadius = 16;
    self.landscapeExitButton.hidden = YES;
    [self.landscapeExitButton addTarget:self action:@selector(dismissModal) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.landscapeExitButton];

    // Bottom-right floating toolbar (Image-2): provider list + reload icons.
    self.landscapeToolbar = [[UIView alloc] initWithFrame:CGRectZero];
    self.landscapeToolbar.backgroundColor = YTMULyricFill(self.view);
    self.landscapeToolbar.layer.cornerRadius = 17;
    self.landscapeToolbar.layer.masksToBounds = YES;
    self.landscapeToolbar.hidden = YES;
    [self.view addSubview:self.landscapeToolbar];

    self.landscapeProviderButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.landscapeProviderButton.tintColor = YTMULyricInk(0.9, 0.9, self.view);
    if (@available(iOS 13.0, *)) {
        UIImage *pImg = [UIImage systemImageNamed:@"list.bullet"];
        if (pImg) [self.landscapeProviderButton setImage:pImg forState:UIControlStateNormal];
    }
    if (!self.landscapeProviderButton.currentImage) {
        [self.landscapeProviderButton setTitle:@"..." forState:UIControlStateNormal];
        [self.landscapeProviderButton setTitleColor:YTMULyricInk(0.9, 0.9, self.view) forState:UIControlStateNormal];
    }
    self.landscapeProviderButton.accessibilityLabel = @"Lyric providers";
    [self.landscapeProviderButton addTarget:self action:@selector(ytmu_openProviderMenuFromView:) forControlEvents:UIControlEventTouchUpInside];
    [self.landscapeToolbar addSubview:self.landscapeProviderButton];

    self.landscapeReloadButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.landscapeReloadButton.tintColor = YTMULyricInk(0.9, 0.9, self.view);
    if (@available(iOS 13.0, *)) {
        UIImage *rImg = [UIImage systemImageNamed:@"arrow.clockwise"];
        if (rImg) [self.landscapeReloadButton setImage:rImg forState:UIControlStateNormal];
    }
    if (!self.landscapeReloadButton.currentImage) {
        [self.landscapeReloadButton setTitle:@"R" forState:UIControlStateNormal];
        [self.landscapeReloadButton setTitleColor:YTMULyricInk(0.9, 0.9, self.view) forState:UIControlStateNormal];
    }
    self.landscapeReloadButton.accessibilityLabel = @"Reload lyrics";
    [self.landscapeReloadButton addTarget:self action:@selector(ytmu_toolbarReload:) forControlEvents:UIControlEventTouchUpInside];
    [self.landscapeToolbar addSubview:self.landscapeReloadButton];

    self.landscapeTapticButton = [self ytmu_streamButtonWithImage:@"waveform"
                                                          action:@selector(ytmu_toggleTapticStream:)];
    [self.landscapeToolbar addSubview:self.landscapeTapticButton];
    self.landscapeSingButton = [self ytmu_streamButtonWithImage:@"mic"
                                                        action:@selector(ytmu_toggleSingStream:)];
    [self.landscapeToolbar addSubview:self.landscapeSingButton];

    // Retranslate the current song through the current provider: same force
    // fetch the reload path uses, but it keeps the on-screen lyrics and the
    // caches, so nothing flashes empty while the new translation streams in.
    UIButton *retranslateBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    retranslateBtn.tag = YTMURetranslateTag;
    retranslateBtn.tintColor = YTMULyricInk(0.9, 0.9, self.view);
    if (@available(iOS 13.0, *)) {
        // iOS 13 symbol only; a nil image falls through to the text title.
        UIImage *tImg = [UIImage systemImageNamed:@"globe"];
        if (tImg) {
            [retranslateBtn setImage:tImg forState:UIControlStateNormal];
            [retranslateBtn setTitle:@"" forState:UIControlStateNormal];
        }
    }
    if (!retranslateBtn.currentImage) {
        [retranslateBtn setTitle:@"T" forState:UIControlStateNormal];
        [retranslateBtn setTitleColor:YTMULyricInk(0.9, 0.9, self.view) forState:UIControlStateNormal];
        retranslateBtn.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    }
    retranslateBtn.accessibilityLabel = @"Retranslate lyrics";
    [retranslateBtn addTarget:self action:@selector(ytmu_retranslateTapped:) forControlEvents:UIControlEventTouchUpInside];
    [self.landscapeToolbar addSubview:retranslateBtn];

    // Provider switcher (Image-1 style): [<] [list] [name i/n] [>] so the
    // source can be flipped anytime without re-probing. Stepper tags are
    // the signed step (-1/+1), handled by ytmu_stepProvider:.
    self.providerPrevButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.providerPrevButton.tag = -1;
    if (@available(iOS 13.0, *)) {
        UIImage *pImg = [UIImage systemImageNamed:@"chevron.left"];
        if (pImg) [self.providerPrevButton setImage:pImg forState:UIControlStateNormal];
    }
    if (!self.providerPrevButton.currentImage) {
        [self.providerPrevButton setTitle:@"<" forState:UIControlStateNormal];
    }
    self.providerPrevButton.accessibilityLabel = @"Previous lyric provider";
    [self.providerPrevButton addTarget:self action:@selector(ytmu_stepProvider:) forControlEvents:UIControlEventTouchUpInside];
    [self ytmu_wireStepperPress:self.providerPrevButton];
    [self.landscapeToolbar addSubview:self.providerPrevButton];

    self.providerNextButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.providerNextButton.tag = 1;
    if (@available(iOS 13.0, *)) {
        UIImage *nImg = [UIImage systemImageNamed:@"chevron.right"];
        if (nImg) [self.providerNextButton setImage:nImg forState:UIControlStateNormal];
    }
    if (!self.providerNextButton.currentImage) {
        [self.providerNextButton setTitle:@">" forState:UIControlStateNormal];
    }
    self.providerNextButton.accessibilityLabel = @"Next lyric provider";
    [self.providerNextButton addTarget:self action:@selector(ytmu_stepProvider:) forControlEvents:UIControlEventTouchUpInside];
    [self ytmu_wireStepperPress:self.providerNextButton];
    [self.landscapeToolbar addSubview:self.providerNextButton];

    self.providerSwitcherLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.providerSwitcherLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    self.providerSwitcherLabel.textAlignment = NSTextAlignmentCenter;
    self.providerSwitcherLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.providerSwitcherLabel.text = @"—";
    self.providerSwitcherLabel.userInteractionEnabled = NO;
    [self.landscapeToolbar addSubview:self.providerSwitcherLabel];

    self.providerCandidates = nil;
    self.providerIndex = -1;
    // Typewriter reveal + streaming translation state (Source/LyricsStream.x).
    self.typeState = [NSMutableDictionary dictionary];
    self.typeRows = [NSMutableSet set];
    self.typeLastWall = 0;
    self.tstreamClient = nil;
    self.tstreamVideoID = nil;

    self.fpsLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 64, 140, 24)];
    self.fpsLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.fpsLabel.textColor = YTMULyricInk(0.7, 0.75, self.view);
    self.fpsLabel.hidden = YES;
    self.fpsLabel.autoresizingMask = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleBottomMargin;
    [self.view addSubview:self.fpsLabel];
    self.fpsTicks = 0;
    self.fpsWindowStart = 0;
    self.lastVolume = -1;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(ytmu_volumeChanged:) name:@"AVSystemController_SystemVolumeDidChangeNotification" object:nil];

    self.lyrics = @[];
    // A cleared payload must not leave the previous song's windows in the
    // table the tick scans.
    [self ytmu_rebuildTimingTable];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleSongChange:) name:@"YTMUSongDidChange" object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleLyricsDidLoad:) name:@"YTMULyricsDidLoad" object:nil];
    // The auto-open switch can be flipped while this panel is up (from the
    // settings page), and the user expects it to go away rather than stay
    // stranded until the next rotation. The tick re-checks at ~1/s as a backstop
    // for a write that does not raise the notification.
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(ytmu_settingsChanged:)
                                                 name:NSUserDefaultsDidChangeNotification
                                               object:nil];

    // Two-rate tick: the link runs at 120fps so ANIMATIONS (wipe mask,
    // activation pop, scrolling) stay smooth, but lyric STATE work stays
    // cheap -- incremental scan, rasterized labels, TextKit layout only on
    // content change, mask-path rewrite only when the word quantum changes.
    // (braccato's web engine is built the same way: near-zero per-frame
    // work, cached measurement, culled lines.)
    self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(updatePlaybackTime)];
    if (@available(iOS 15.0, *)) {
        // (60, rate, rate): the 60 floor keeps the range open on a ProMotion
        // panel when the preference asks for 60 -- pinning min=max=60 is the
        // requested cap, not a lockstep rate.
        NSInteger rate = YTMUAnimFrameRate();
        self.displayLink.preferredFrameRateRange = CAFrameRateRangeMake(60, rate, rate);
    } else if ([self.displayLink respondsToSelector:@selector(setPreferredFramesPerSecond:)]) {
        self.displayLink.preferredFramesPerSecond = 120;
    }
    [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];

    [self ytmu_refreshOffsetLabel];
    // Apply background-keyed chrome once up front (falls back to the OS
    // theme until the first artwork brightness probe lands).
    [self ytmu_refreshChromeInk];
    [self ytmu_refreshProviderSwitcher];
}

- (void)ytmu_refreshOffsetLabel {
    if (!self.offsetButton) return;
    double offset = (g_currentVideoID.length) ? YTMULyricsOffsetForVideoID(g_currentVideoID) : 0.0;
    if (fabs(offset) < 0.05) {
        [self.offsetButton setTitle:@"±0.0s" forState:UIControlStateNormal];
    } else {
        [self.offsetButton setTitle:[NSString stringWithFormat:@"%+.1fs", offset] forState:UIControlStateNormal];
    }
}

- (void)ytmu_nudgeOffset:(UIButton *)sender {
    double delta = (sender.tag == 0) ? -0.5 : 0.5;
    double offset = YTMULyricsOffsetForVideoID(g_currentVideoID);
    offset += delta;
    if (offset > 30.0) offset = 30.0;
    if (offset < -30.0) offset = -30.0;
    YTMULyricsSetOffsetForVideoID(g_currentVideoID, offset);
    [self ytmu_refreshOffsetLabel];
}

- (void)ytmu_resetOffset {
    YTMULyricsSetOffsetForVideoID(g_currentVideoID, 0.0);
    [self ytmu_refreshOffsetLabel];
}

- (void)dismissModal {
    // Legacy surfaces only (modal sheet / embedded panel / landscape
    // fullscreen). The merged portrait page is YTMUMergedLyricsView
    // and closes itself; it never reaches this controller.
    if (self.presentingViewController || self.navigationController.presentingViewController) {
        BOOL mergedModal = self.isModal &&
            self.modalPresentationStyle == UIModalPresentationFullScreen &&
            !YTMUIsInterfaceLandscape() &&
            YTMULGFeatureEnabled(@"lyricsV2Enabled");
        [self dismissViewControllerAnimated:!mergedModal completion:nil];
        if (mergedModal) {
            [self ytmu_collapseRevealedNativeLyrics];
            return;
        }
        // Whatever this sheet was covering is about to become visible. If it is
        // another lyrics surface, the user is left looking at two of them and
        // the second one has no close control they know about, so it goes too.
        // Deferred past the dismissal animation: the panel only becomes the
        // top-most controller once our view is out of the way.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self ytmu_collapseRevealedNativeLyrics];
        });
        return;
    }
    // Embedded (engagement panel tag 9999): leaving means putting the panel
    // back exactly as we found it. ytmu_assertOnTop hides our siblings (and the
    // panel's own header, so only one close control is ever on screen) and
    // nothing un-hid them before, which left a blank panel after leaving.
    // The whole branch is behind the superview test: with no container we are
    // not embedded in anything (the panel already dropped us, or this was a
    // sheet that never landed in one), and un-hiding a panel we never touched
    // or collapsing a host that does not own us would take an unrelated view
    // down on the way out.
    if (self.view.superview) {
        [self ytmu_restoreHostingPanelChrome];
        self.view.hidden = YES;
        sendDebugLog(@"[MUSIC] landscape exit: hid embedded lyrics view");
        // The panel itself has to go too, otherwise a landscape user who
        // reached this state through the embedded panel is left looking at it.
        // Safe by construction: if no collapse selector answers, the panel
        // simply shows its own content again, with its own close control back
        // in the header.
        [self ytmu_collapseHostingPanel];
    }
}

// Close the fullscreen, whoever asked for it (rotate to portrait, the auto-open
// switch going off, and the exit buttons keep their own path through
// dismissModal). Two things this adds on top of the dismissal itself:
//
//   1. The "stay closed" latch. updateLyrics: un-hides the view on any
//      payload, and YTMULyricsDidLoad is process-wide and filtered only by
//      video id, so a fetch belonging to a sibling instance landed here after
//      the close and brought the panel straight back.
//   2. The state a close must release. Left latched, the next open sits at
//      "Waiting..." until the 45s fetch-slot reclaim, because this instance
//      still owns the instance slot and possibly the process-wide one.
- (void)ytmu_closeFullscreenWithReason:(NSString *)reason {
    if (YTMUIsClosedByRotation(self)) {
        sendDebugLog(@"[MUSIC] landscape fullscreen already closed, ignoring repeat close");
        return;
    }
    YTMUSetClosedByRotation(self, YES);
    sendDebugLog([NSString stringWithFormat:@"[MUSIC] landscape fullscreen closing: %@",
                  reason.length ? reason : @"unspecified"]);

    // Producers first, in the order that stops them from repainting a view
    // that is on its way out: the provider probe, the retranslate latch (which
    // also restores the toolbar) and the translate stream. The stream is
    // cancelled BEFORE the dismissal, so a line cannot land between the close
    // and the teardown.
    [self ytmu_stopProviderPoll];
    [self ytmu_setProbing:NO];
    if (s_retranslateRunning) [self ytmu_endRetranslate:NO];
    [self ytmu_cancelTranslateStream];

    self.isLoading = NO;
    self.loadingSince = nil;
    // Only the instance that claimed the process-wide slot may hand it back: a
    // sibling instance fetching the same song would otherwise lose its own.
    NSString *mine = self.loadingVideoID;
    if (g_globalLoadingInFlight && mine.length && [g_globalLoadingVideoID isEqualToString:mine]) {
        YTMUReleaseGlobalFetch();
    }
    // Visible: from here the view is never on screen again for this instance
    // (dismissModal hides the embedded one, the dismissal takes the modal's
    // view out of the window), and every re-show path now checks the latch.
    [self dismissModal];
}

// The auto-open switch has the final word over the panel it owns. Read from the
// tick (~1/s) and from the settings-changed notification, so switching it off
// while the fullscreen is up takes the panel down immediately instead of
// stranding it until the next rotation.
- (void)ytmu_enforceFullscreenAutoOpen {
    if (YTMULandscapeAutoOpenEnabled()) return;
    // The switch governs the LANDSCAPE fullscreen only: a portrait bottom sheet
    // opened by a tap belongs to that tap, and must survive the switch.
    if (!YTMUIsInterfaceLandscape()) return;
    if (YTMUIsClosedByRotation(self)) return;
    if (self.view.hidden || self.view.alpha < 0.05 || !self.view.window) return;
    [self ytmu_closeFullscreenWithReason:@"lyricsFullscreenAutoOpen switched off"];
}

- (void)ytmu_settingsChanged:(NSNotification *)note {
    // App defaults churn (YT writes its own keys constantly), so keep this to
    // one dictionary read and a pointer-free decision. NSUserDefaults posts on
    // whichever thread wrote; the work itself is main-thread UI.
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self ytmu_settingsChanged:note];
        });
        return;
    }
    [self ytmu_enforceFullscreenAutoOpen];
    // The tick honors the 60/120 frame-rate preference live: the link exists
    // for the life of the panel, so the range has to be re-applied here (the
    // scrubber link re-reads it the same way from its own hook file).
    if (self.displayLink) {
        if (@available(iOS 15.0, *)) {
            NSInteger rate = YTMUAnimFrameRate();
            self.displayLink.preferredFrameRateRange = CAFrameRateRangeMake(60, rate, rate);
        }
    }
}

// Undo everything ytmu_assertOnTop hid while our lyrics were on top. The panel
// header is a sibling of the content container, so it is restored separately.
- (void)ytmu_restoreHostingPanelChrome {
    UIView *container = self.view.superview;
    if (!container) return;
    for (UIView *sub in container.subviews) {
        if (sub != self.view && sub.tag != 9999) sub.hidden = NO;
    }
    // The re-order below is meaningless without a parent, and the header is a
    // child of it: bail rather than un-hide views in a container the window has
    // already torn down.
    UIView *parent = container.superview;
    if (!parent) return;
    UIView *panelHeader = YTMUPanelHeaderSibling(container);
    if (panelHeader) {
        panelHeader.hidden = NO;
        [parent bringSubviewToFront:panelHeader];
    }
    [parent bringSubviewToFront:container];
}

// The panel our view is embedded in, or nil. _viewControllerForAncestor
// answers the NEAREST controller, which for our own view is this very
// controller (and for the embedded instance the next hop up is whatever sheet
// happens to be above us), so walk the responder chain and keep the first
// controller that is neither us nor a sibling of ours AND that demonstrably
// contains our view. A host we cannot prove owns us is a host we must not
// collapse: that was how the last-resort dismissal could take an unrelated
// view controller down with it.
- (UIViewController *)ytmu_resolveHostingPanel {
    for (UIView *v = self.view; v; v = v.superview) {
        // nextResponder is typed UIResponder *, so the class test and the cast
        // both have to happen here.
        id responder = [v nextResponder];
        if (![responder isKindOfClass:[UIViewController class]]) continue;
        UIViewController *vc = (UIViewController *)responder;
        if ((UIViewController *)self == vc) continue;
        if ([vc isKindOfClass:[YTMULyricsViewController class]]) continue;
        if (!YTMUViewIsInsideView(self.view, vc.view)) continue;
        return vc;
    }
    return nil;
}

// One guarded pass of the collapse selector list over one target. Every hop is
// behind respondsToSelector + @try, and the call is wrapped: an unknown YT
// selector must never cost the user their way out of the panel. YES when a
// selector actually answered, so the caller knows whether to keep looking.
- (BOOL)ytmu_tryCollapseTarget:(id)target {
    if (!target) return NO;
    SEL oneArgBool[] = {
        @selector(dismissEngagementPanelAnimated:),
        @selector(closeEngagementPanelAnimated:),
        @selector(hideEngagementPanelAnimated:),
    };
    SEL noArg[] = {
        @selector(collapseEngagementPanel),
        @selector(dismissEngagementPanel),
    };
    for (NSUInteger i = 0; i < sizeof(oneArgBool) / sizeof(oneArgBool[0]); i++) {
        if (![target respondsToSelector:oneArgBool[i]]) continue;
        @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [target performSelector:oneArgBool[i] withObject:@YES];
#pragma clang diagnostic pop
            sendDebugLog([NSString stringWithFormat:@"[MUSIC] landscape exit: collapsed panel via %@",
                          NSStringFromSelector(oneArgBool[i])]);
            return YES;
        } @catch (NSException *e) {
            sendDebugLog(@"[WARN] landscape exit: panel collapse selector threw");
        }
    }
    for (NSUInteger i = 0; i < sizeof(noArg) / sizeof(noArg[0]); i++) {
        if (![target respondsToSelector:noArg[i]]) continue;
        @try {
            YTMUInvokeNoArgs(target, noArg[i]);
            sendDebugLog([NSString stringWithFormat:@"[MUSIC] landscape exit: collapsed panel via %@",
                          NSStringFromSelector(noArg[i])]);
            return YES;
        } @catch (NSException *e) {
            sendDebugLog(@"[WARN] landscape exit: panel collapse selector threw");
        }
    }
    return NO;
}

// Collapse/dismiss the panel our view is embedded in.
- (void)ytmu_collapseHostingPanel {
    UIViewController *host = [self ytmu_resolveHostingPanel];
    if (!host) {
        sendDebugLog(@"[MUSIC] landscape exit: no host view controller, panel left as-is");
        return;
    }
    NSMutableArray *targets = [NSMutableArray array];
    [targets addObject:host];
    id container = g_activeEngagementPanelContainer;
    if (container && ![container isEqual:host]) [targets addObject:container];
    for (id target in targets) {
        if ([self ytmu_tryCollapseTarget:target]) return;
    }
    // Last resort: the panel VC is itself presented, so dismissing it is the
    // one exit that always exists. Gated on the host really containing our view
    // (the resolver proved that) and on it not already going away: with the
    // view detached -- the panel collapsed itself first, say -- there is
    // nothing of ours left in it, and dismissing it would take a controller
    // the user never had on screen down with them.
    if (YTMUViewIsInsideView(self.view, host.view) && !host.isBeingDismissed &&
        (host.presentedViewController || host.presentingViewController)) {
        [host dismissViewControllerAnimated:YES completion:nil];
        sendDebugLog(@"[MUSIC] landscape exit: dismissed hosting panel");
        return;
    }
    sendDebugLog(@"[MUSIC] landscape exit: no collapse selector, native panel left visible");
}

// Nothing lyrics-shaped may survive our fullscreen. Closing it can uncover the
// native panel we were covering (tag 9999's host, the engagement panel behind
// the sheet, or a lyrics panel presented under us), and a second lyrics view
// with no close control of its own is worse than no lyrics view at all. Runs
// after the dismissal animation, so the thing we are looking for is on top by
// then.
//
// Two ways to tell something is still up: our own tag-9999 view is on screen,
// or the top-most controller IS a lyrics panel. Both are proofs, not guesses,
// which is what lets the dismissal fallback below stay safe.
//
// Reachability, most precise first: the controller that owns the tag-9999 view,
// the tracked engagement panel container, and the top-most controller when it
// is itself a lyrics panel. Same guarded selector pass as the hosting-panel
// collapse, and the same "refuse unless it owns us" rule on the dismissal.
- (void)ytmu_collapseRevealedNativeLyrics {
    UIView *tagged = YTMULyricsTaggedViewOnScreen();
    UIViewController *top = topMostViewController();
    BOOL topIsLyricsPanel = isLyricsEngagementPanel(top);
    if (!tagged && !topIsLyricsPanel) {
        sendDebugLog(@"[MUSIC] landscape exit: nothing lyrics-shaped left behind, no collapse needed");
        return;
    }
    NSMutableArray *targets = [NSMutableArray array];
    UIViewController *panelHost = nil;
    for (UIView *v = tagged; v && !panelHost; v = v.superview) {
        id responder = [v nextResponder];
        if (![responder isKindOfClass:[UIViewController class]]) continue;
        UIViewController *vc = (UIViewController *)responder;
        if ([vc isKindOfClass:[YTMULyricsViewController class]]) continue;
        if (!YTMUViewIsInsideView(tagged, vc.view)) continue;
        panelHost = vc;
    }
    if (panelHost) [targets addObject:panelHost];
    id container = g_activeEngagementPanelContainer;
    if (container && ![container isEqual:panelHost]) [targets addObject:container];
    if (top && topIsLyricsPanel && ![targets containsObject:top]) [targets addObject:top];

    for (id target in targets) {
        if ([self ytmu_tryCollapseTarget:target]) return;
    }
    // Fallbacks, each behind a proof: the controller that demonstrably contains
    // the lyrics view, or a top-most controller already identified as a lyrics
    // panel. Never this controller, and never a view controller we cannot show
    // is lyrics-shaped.
    UIViewController *dismissible = panelHost ?: (topIsLyricsPanel ? top : nil);
    UIView *proof = tagged ?: top.view;
    if (dismissible && dismissible != (UIViewController *)self && !dismissible.isBeingDismissed &&
        YTMUViewIsInsideView(proof, dismissible.view) &&
        (dismissible.presentedViewController || dismissible.presentingViewController)) {
        [dismissible dismissViewControllerAnimated:YES completion:nil];
        sendDebugLog([NSString stringWithFormat:@"[MUSIC] landscape exit: dismissed revealed %@",
                      panelHost ? @"native lyrics panel" : @"lyrics panel"]);
        return;
    }
    sendDebugLog(@"[WARN] landscape exit: a lyrics view is still on screen and no collapse path answered");
}

// Video titles carry qualifiers the track name does not ("(Official Video)",
// "- Topic", "【MV】", "| 4K"). Keep the first segment, drop the bracketed
// qualifiers, so the full screen header reads like the song it is.
- (NSString *)ytmu_cleanVideoTitle:(NSString *)raw {
    return YTMUCleanVideoTitle(raw);
}

// The download's own file name is "<author> - <title>" (the same join the
// downloader uses), and offline it is the last identity available. Split at the
// LAST " - " so an author containing a dash cannot eat the song name; a name
// with no separator is treated as a title, not fabricate an artist.
- (void)ytmu_fillFromLocalMediaNameTitle:(NSString * __strong *)title artist:(NSString * __strong *)artist {
    YTMUFillFromLocalMediaName([self ytmu_artworkTargetVideoID], title, artist);
}

// True when `txt` is one of the loaded lyric lines. The merged lyrics
// view lives inside the watch view, so the now-playing label scrape
// below used to walk into our own table and promote the current line
// (largest type on screen) to the header title and the next line to
// the artist; once written they were not "junk", so nothing ever
// corrected them. The scrape now skips our view entirely, and this
// check evicts a header value that is a lyric line regardless of how
// it got there, so the real title/artist can take the slot.
- (BOOL)ytmu_headerTextIsLyricLine:(NSString *)txt {
    return YTMUHeaderTextIsLyricLine(self.lyrics, txt);
}

- (void)ytmu_updateLandscapeMetadata {
    // Safety net for the cover: every path that refreshes this header (the song
    // change, the stream's meta event, a layout pass) also makes sure the new
    // song's artwork is on its way, so the fullscreen card never waits for the
    // lyrics. ytmu_requestArtworkOnce: makes it a no-op once asked for.
    [self ytmu_requestArtworkOnce:[self ytmu_artworkTargetVideoID]];
    // Priority: server song info (the real track name/artist, the same
    // metadata the lyrics were fetched with) > player video details > the
    // visible now-playing labels. playerResponse is frequently nil and its
    // title is the video title, so it never outranks the server's.
    NSString *title = self.lastSongTitle.length ? self.lastSongTitle : nil;
    NSString *artist = self.lastSongArtist.length ? self.lastSongArtist : nil;
    // A junk "server" title (album-panel label cached upstream, Build
    // 514) or title==artist falls through to videoDetails/scrape below
    // instead of being written back over the header every layout pass.
    if (YTMUIsMetadataJunkText(title)) title = nil;
    if (YTMUIsMetadataJunkText(artist)) artist = nil;
    if (!title.length && [self ytmu_headerTextIsLyricLine:self.landscapeTitleLabel.text]) {
        self.landscapeTitleLabel.text = nil;
    }
    if (!artist.length && [self ytmu_headerTextIsLyricLine:self.landscapeArtistLabel.text]) {
        self.landscapeArtistLabel.text = nil;
    }
    if (title.length && [title isEqualToString:artist]) artist = nil;
    if (!title.length || !artist.length) {
        @try {
            YTPlayerViewController *player = g_activePlayer;
            if (player && [player respondsToSelector:@selector(playerResponse)]) {
                YTPlayerResponse *resp = player.playerResponse;
                if (resp && [resp respondsToSelector:@selector(playerData)]) {
                    YTIPlayerResponse *data = resp.playerData;
                    if (data && [data respondsToSelector:@selector(videoDetails)]) {
                        YTIVideoDetails *details = data.videoDetails;
                        if (details) {
                            if (!title.length && [details respondsToSelector:@selector(title)]) {
                                title = [self ytmu_cleanVideoTitle:details.title];
                            }
                            if (!artist.length && [details respondsToSelector:@selector(author)]) {
                                artist = [self ytmu_cleanVideoTitle:details.author];
                            }
                        }
                    }
                }
            }
        } @catch (NSException *e) {
            // Keep whatever we already had; a throwing accessor is not a
            // reason to blank the header.
        }
    }
    // Still missing something (offline, or the player objects are empty):
    // scrape the now-playing labels. It only fills gaps, never overwrites.
    if (!title.length || !artist.length) {
        [self ytmu_updateLandscapeMetadataFromNowPlayingLabels];
        if (!title.length && !YTMUIsMetadataJunkText(self.landscapeTitleLabel.text)) {
            title = self.landscapeTitleLabel.text;
        }
        if (!artist.length && !YTMUIsMetadataJunkText(self.landscapeArtistLabel.text)) {
            artist = self.landscapeArtistLabel.text;
        }
    }
    // Last stop before the header goes nameless: the downloaded file's own
    // name, "<author> - <title>". Offline this is the ONLY identity left --
    // playerResponse is nil and the now-playing labels are underneath our
    // fullscreen panel -- and it is why an offline song used to sit on a
    // placeholder instead of its name.
    if (!title.length || !artist.length) {
        [self ytmu_fillFromLocalMediaNameTitle:&title artist:&artist];
    }
    // Never blank a known value: playerResponse goes nil mid-transition.
    // Scraped label text is NOT promoted into lastSongTitle/lastSongArtist:
    // that pair is the server's real track metadata and must stay clean (it
    // also decides whether a metadata re-fetch is still needed).
    // An unknown title stays EMPTY: a generic "Now Playing" reads as a real
    // title to anyone glancing at the panel, which is worse than a gap.
    if (title.length) {
        if (![self.landscapeTitleLabel.text isEqualToString:title]) {
            self.landscapeTitleLabel.text = title;
        }
    }
    if (artist.length) {
        if (![self.landscapeArtistLabel.text isEqualToString:artist]) {
            self.landscapeArtistLabel.text = artist;
        }
    }
}

// One metadata round trip per song change: the server knows the real track
// name for any video id, so the full screen header is never left on
// "Now Playing" waiting for playerResponse to arrive.
// The title/artist now come from the stream's `meta` event (see
// ytmu_handleStreamEvent in LyricsStream.x), which the server emits BEFORE its
// cache gate, so it arrives on every path -- including the cache hit that used
// to come back with nothing and force this call to exist.
//
// This stays as a function because the three song-change sites still call it,
// and the latch is still wanted: the stream is opened per song, but the panel
// can be re-entered for the SAME song, and without the latch the metadata
// would be re-applied (and the landscape header re-laid out) every time. Now
// it costs nothing -- it reads the latch and returns.
- (void)ytmu_requestSongMetaForVideo:(NSString *)videoID {
    if (!videoID.length) return;
    if ([videoID isEqualToString:self.songMetaVideoID] &&
        (self.lastSongTitle.length || self.lastSongArtist.length)) {
        return;
    }
    // No request. The stream owns this now. Latch optimistically so a second
    // call before `meta` arrives does not queue anything either; ytmu_handleStreamEvent
    // clears the latch when a song change resets the panel.
    self.songMetaVideoID = videoID;
}

// Exact-match UI chrome words that are never a song title/artist. The
// now-playing scrape once promoted a Retry button's label ("重試" in the
// Build 512 screenshot) to the header title and it stuck, because the
// needTitle check only treated empty/"Now Playing" as missing.
static BOOL YTMUIsMetadataJunkText(NSString *txt) {
    if (!txt.length) return YES;
    NSString *low = [txt stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
    if (!low.length) return YES;
    if ([low isEqualToString:@"now playing"]) return YES;
    if ([low hasPrefix:@"now playing"]) return YES;
    // YT panel chrome labels the scrape walks past ("播放內容：" above
    // the embedded lyrics, Build 527 screenshot title).
    if ([low hasPrefix:@"播放內容"] || [low hasPrefix:@"播放内容"]) return YES;
    // Live/explicit badges are labels in the same band as title/artist
    // and were scraped as the header title (直播中 for Nicole Kidman /
    // ADELA). Exact badge phrases only: a song called "Live Forever"
    // is not a badge.
    for (NSString *w in @[@"直播中", @"正在直播", @"直播", @"現場直播", @"现场直播",
                          @"live", @"live now", @"streaming live", @"on air",
                          @"兒童不宜", @"儿童不宜", @"explicit"]) {
        if ([low isEqualToString:w]) return YES;
    }
    if ([low hasPrefix:@"直播中"] || [low hasPrefix:@"正在直播"]) return YES;
    // Album/playlist panel labels ("「現主時」合輯" peek sheet under the
    // player) are in the same hierarchy the scrape walks, at header
    // font sizes: never a song title or artist.
    if (low.length > 2 && [low hasSuffix:@"合輯"]) return YES;
    // Retry / try-again family (the Build 512 "重試" title).
    if ([low isEqualToString:@"retry"] || [low isEqualToString:@"try again"] ||
        [low isEqualToString:@"try again?"] || [low hasPrefix:@"retry "] ||
        [low isEqualToString:@"reload"]) return YES;
    // Generic chrome verbs.
    for (NSString *w in @[@"cancel", @"close", @"back", @"ok", @"done", @"yes", @"no",
                          @"取消", @"關閉", @"关闭", @"返回", @"確定", @"确定", @"完成",
                          @"重試", @"重试", @"再試す", @"もう一度", @"再試行"]) {
        if ([low isEqualToString:w]) return YES;
    }
    return NO;
}

- (void)ytmu_collectNowPlayingLabelsIn:(UIView *)view depth:(NSInteger)depth out:(NSMutableArray *)out {
    if (!view || depth > 7) return;
    // Never scrape our own page: inside the watch view, our
    // table's current/next lyric lines are the biggest labels in the
    // hierarchy the scrape walks, and they used to become the header
    // title/artist. Any table view is lyric rows, not metadata.
    if (view == self.view || [view isKindOfClass:[UITableView class]]) return;
    // A button's title label is chrome ("Retry"), never metadata: do not
    // scrape inside buttons at all.
    if ([view isKindOfClass:[UIButton class]]) return;
    // The Sing mode bar's buttons are UILabels ("Vocals only", "Normal",
    // "Background only"). When it sits over the player the metadata scrape
    // picked the first two as the song title and artist -- skip OUR control
    // before walking its subviews, not just its exact texts (the labels are
    // localised in other builds).
    Class vocalBar = NSClassFromString(@"YTMUVocalSeparationBar");
    if (vocalBar && [view isKindOfClass:vocalBar]) return;
    if ([view isKindOfClass:[UILabel class]]) {
        UILabel *lbl = (UILabel *)view;
        NSString *txt = [lbl.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        // Zero-size / hidden / fully transparent labels are placeholders
        // (collapsed cells, our own injected chip copies): never a song name.
        BOOL visible = (lbl.bounds.size.width > 1.0 && lbl.bounds.size.height > 1.0 &&
                        !lbl.hidden && lbl.alpha > 0.05);
        if (txt.length >= 2 && txt.length <= 100 && visible) {
            NSString *low = txt.lowercaseString;
            // The live badge is never metadata, in either slot.
            BOOL isLive = ([txt containsString:@"直播"] ||
                           [low isEqualToString:@"live"] || [low hasPrefix:@"live "]);
            // Audio-quality rows ("網頁 44.1 kHz 採樣率", "Lossless") sit in the
            // same hierarchy and are never the song name.
            BOOL quality = ([low containsString:@"khz"] || [low containsString:@"kbps"] ||
                            [low containsString:@"lossless"] || [low containsString:@"web:"] ||
                            [low containsString:@"web "] || [low containsString:@"串流"] ||
                            [low containsString:@"采样"] || [low containsString:@"採樣"] ||
                            [low containsString:@"音质"] || [low containsString:@"音質"] ||
                            [low containsString:@"web/"]);
            BOOL junk = quality || isLive || YTMUIsMetadataJunkText(txt) ||
                        ([txt containsString:@"歌詞"] || [txt containsString:@"歌词"] ||
                         [low containsString:@"lyric"] || [low containsString:@"unavailable"] ||
                         [txt containsString:@"沒有歌詞"] || [txt containsString:@"没有歌词"]);
            // Skip time labels like "1:23" / "1:23 / 4:56".
            if (!junk) {
                NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"0123456789: /-"];
                if ([txt rangeOfCharacterFromSet:[allowed invertedSet]].location == NSNotFound) junk = YES;
            }
            if (!junk) {
                CGRect r = [lbl convertRect:lbl.bounds toView:nil];
                [out addObject:@{@"text": txt, @"y": @(r.origin.y),
                                 @"size": @(lbl.font.pointSize), @"live": @(isLive)}];
            }
        }
    }
    for (UIView *sub in view.subviews) {
        [self ytmu_collectNowPlayingLabelsIn:sub depth:depth + 1 out:out];
    }
}

- (void)ytmu_updateLandscapeMetadataFromNowPlayingLabels {
    BOOL needTitle = YTMUIsMetadataJunkText(self.landscapeTitleLabel.text) ||
        [self ytmu_headerTextIsLyricLine:self.landscapeTitleLabel.text];
    BOOL needArtist = YTMUIsMetadataJunkText(self.landscapeArtistLabel.text) ||
        [self ytmu_headerTextIsLyricLine:self.landscapeArtistLabel.text];
    if (!needTitle && !needArtist) return;
    // The now-playing VC is the primary source, but it can be swapped out
    // (expanded/collapsed player); the topmost VC covers those cases.
    NSMutableArray<UIViewController *> *roots = [NSMutableArray array];
    UIViewController *np = g_activeNowPlayingVC;
    if (np.isViewLoaded) [roots addObject:np];
    UIViewController *top = topMostViewController();
    if (top.isViewLoaded && top != np && top != (UIViewController *)self) [roots addObject:top];
    NSMutableArray *found = [NSMutableArray array];
    for (UIViewController *vc in roots) {
        [self ytmu_collectNowPlayingLabelsIn:vc.view depth:0 out:found];
        for (UIViewController *child in vc.childViewControllers) {
            if (child.isViewLoaded) [self ytmu_collectNowPlayingLabelsIn:child.view depth:0 out:found];
        }
    }
    if (found.count == 0) return;
    // Biggest type is the title (the now-playing screen sizes it largest),
    // the artist is the next one down. Falling back to pure vertical order
    // when every label shares a font size.
    [found sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double sa = [a[@"size"] doubleValue], sb = [b[@"size"] doubleValue];
        if (sa > sb) return NSOrderedAscending;
        if (sb > sa) return NSOrderedDescending;
        return [a[@"y"] compare:b[@"y"]];
    }];
    // Dedupe. Live badges were filtered as junk above, so neither slot
    // can fall back to badge text.
    NSMutableArray *ordered = [NSMutableArray array];
    NSMutableSet *seenTexts = [NSMutableSet set];
    for (NSDictionary *d in found) {
        // Was containsObject: on the dict array with a string argument --
        // never matched, so the same text could fill BOTH slots (the
        // Build 514 "「現主時」合輯 / 「現主時」合輯" title+artist).
        if (![seenTexts containsObject:d[@"text"]]) {
            [seenTexts addObject:d[@"text"]];
            [ordered addObject:d];
        }
    }
    NSString *pickedTitle = nil;
    NSString *pickedArtist = nil;
    for (NSDictionary *d in ordered) {
        if ([d[@"live"] boolValue]) continue;
        if (!pickedTitle) { pickedTitle = d[@"text"]; continue; }
        if (!pickedArtist) pickedArtist = d[@"text"];
    }
    if (needTitle && pickedTitle) self.landscapeTitleLabel.text = pickedTitle;
    if (needArtist && pickedArtist) self.landscapeArtistLabel.text = pickedArtist;
}

- (void)ytmu_updateLandscapeProgress {
    YTMUUpdateProgressViews(self.landscapeProgressTrack, self.landscapeProgressFill,
                            self.landscapeProgressKnob, self.landscapeElapsedLabel,
                            self.landscapeTotalLabel);
}

- (void)ytmu_setLandscapePlaying:(BOOL)playing {
    self.landscapeIsPlaying = playing;
    YTMUSetPlayButtonPlaying(self.landscapePlayButton, playing, self.view);
}

- (void)ytmu_setLandscapeTransportIcons {
    YTMUSetTransportIcons(self.landscapePrevButton, self.landscapeNextButton,
                          self.landscapePlayButton, self.landscapeIsPlaying, self.view);
}

- (NSString *)ytmu_formatTime:(CGFloat)seconds {
    return YTMUFormatTime(seconds);
}

- (void)ytmu_applyLandscapeTheme {
    // Ambient blur follows the sampled artwork brightness (not the OS
    // theme). No-ops when the bucket is unchanged so every-layout calls
    // don't restart the 0.25s crossfade.
    // The snapshot is per INSTANCE: it used to be a function static, so with a
    // modal sheet and the embedded panel both live the second one never
    // applied its own style (it matched the first instance's).
    if (!self.blurView) return;
    UIBlurEffectStyle style = YTMUBgBlurStyle(self.view);
    NSNumber *lastStyle = objc_getAssociatedObject(self, &s_ytmuBlurStyleKey);
    NSNumber *haveStyle = objc_getAssociatedObject(self, &s_ytmuBlurHaveKey);
    if (haveStyle.boolValue && lastStyle.integerValue == (NSInteger)style) return;
    objc_setAssociatedObject(self, &s_ytmuBlurStyleKey, @(style), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, &s_ytmuBlurHaveKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIBlurEffect *effect = [UIBlurEffect effectWithStyle:style];
    [UIView animateWithDuration:0.25 animations:^{
        self.blurView.effect = effect;
    }];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    // Chrome is background-derived, so OS theme flips are ignored once an
    // artwork probe has landed; only re-resolve while still unknown.
    if (@available(iOS 13.0, *)) {
        if (self.traitCollection.userInterfaceStyle != previousTraitCollection.userInterfaceStyle &&
            g_ytmu_bgLight < 0) {
            self.view.backgroundColor = YTMUBgBaseColor(self.view);
            [self ytmu_applyLandscapeTheme];
        }
    }
}

- (void)ytmu_landscapePrev:(UIButton *)sender {
    YTMUTransportPrev();
}

- (void)ytmu_landscapeNext:(UIButton *)sender {
    YTMUTransportNext();
}

- (void)ytmu_landscapePlayPause:(UIButton *)sender {
    if (YTMUTransportPlayPause(self.landscapeIsPlaying))
        [self ytmu_setLandscapePlaying:!self.landscapeIsPlaying];
}

- (BOOL)ytmu_tryTapPlayPauseIn:(UIView *)view depth:(NSInteger)depth {
    return YTMUTryTapPlayPauseIn(view, depth);
}

#pragma mark - Provider actions menu

- (UIButton *)ytmu_streamButtonWithImage:(NSString *)imageName action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.tintColor = YTMULyricInk(0.9, 0.9, self.view);
    b.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    if (@available(iOS 13.0, *)) {
        UIImage *img = [UIImage systemImageNamed:imageName];
        if (img) [b setImage:img forState:UIControlStateNormal];
    }
    b.backgroundColor = YTMULyricFill(self.view);
    b.layer.cornerRadius = 18;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)ytmu_toggleTapticStream:(UIButton *)sender {
    if (YTMUTapticSpeakerIsActive()) {
        YTMUTapticSpeakerStop();
    } else {
        YTMUTapticSpeakerPlay();
    }
    [self ytmu_refreshStreamButtons];
}

- (void)ytmu_toggleSingStream:(UIButton *)sender {
    YTMUSingStreamSetActive(!YTMUSingStreamIsActive());
    [self ytmu_refreshStreamButtons];
}

// Merged-page Sing: one tap cycles Normal -> Instrumental -> Vocals.
// Selecting a stem is the whole action -- the manager's setter starts
// local preparation, server mode prepares the job, and the playback
// tick (already running) takes it from there. Back to Normal restores
// the original player through the same tick.
- (void)ytmu_mergedSingTap:(UIButton *)sender {
    YTMUMergedSingCycleMode();
    [self ytmu_refreshStreamButtons];
}

- (void)ytmu_refreshStreamButtons {
    BOOL taptic = YTMUTapticSpeakerIsActive();
    BOOL sing = YTMUSingStreamIsActive();
    UIColor *on = YTMULyricInk(1.0, 1.0, self.view);
    UIColor *off = [YTMULyricInk(0.9, 0.9, self.view) colorWithAlphaComponent:0.55];
    self.tapticStreamButton.tintColor = taptic ? on : off;
    self.singStreamButton.tintColor = sing ? on : off;
    self.landscapeTapticButton.tintColor = taptic ? on : off;
    self.landscapeSingButton.tintColor = sing ? on : off;
    YTMURefreshMergedSingButton(self.mergedSingButton, self.view);

}

- (void)ytmu_mergedQueueTap:(UIButton *)sender {
    YTMUTransportQueue();
}

- (void)ytmu_mergedLyricsTap:(UIButton *)sender {
    // Already on the lyrics page: the button toggles back to the player
    // cover view by dismissing, mirroring the header close.
    [self dismissModal];
}

- (void)ytmu_headerMenu:(UIButton *)sender {
    [self ytmu_openProviderMenuFromView:sender];
}

- (void)ytmu_toolbarReload:(UIButton *)sender {
    [self forceReloadLyrics];
}

// Retranslate the CURRENT song through the CURRENT provider. Unlike the
// reload button this keeps g_lyricsCache, self.lyrics and every provider
// candidate: the old translation stays on screen while the forced fetch runs,
// so nothing flashes empty and the switcher keeps its index. The button is
// the action only -- the compact [<] [>] + name switcher next to it stays in
// its normal collapsed form (refreshed here, never expanded).
- (void)ytmu_retranslateTapped:(UIButton *)sender {
    NSString *videoID = g_currentVideoID;
    if (!videoID.length || s_retranslateRunning) return;
    // The fetch only runs for the video the sheet is already on; a song that
    // changed under us is handled by handleSongChange: instead.
    if (self.loadingVideoID.length && ![self.loadingVideoID isEqualToString:videoID]) return;
    UILabel *statusLabel = [self.tableView.tableHeaderView viewWithTag:8888];
    if (self.isLoading) {
        // A fetch is already running for this song; the 45s reclaim in
        // fetchLyricsForVideo: covers a dead one.
        if (statusLabel) statusLabel.text = @"Loading...";
        return;
    }
    s_retranslateRunning = YES;
    [self ytmu_refreshProviderSwitcher];
    [self ytmu_setProbing:YES];
    if (statusLabel) statusLabel.text = @"Retranslating...";
    // Same slot bookkeeping forceReloadLyrics uses, so a re-entrant
    // fetchLyricsForVideo: for this video waits instead of duplicating the
    // request, and its 45s reclaim still applies.
    self.isLoading = YES;
    self.loadingSince = [NSDate date];
    self.loadingVideoID = videoID;
    sendDebugLog([NSString stringWithFormat:@"[MUSIC] retranslate requested for %@", videoID]);

    // No Turnstile gate: fire it now and let the server pool cover the JWT.
    // The 10s "JWT timeout" fallback that used to race this is gone -- there is
    // no second fetch to fall back to, so the request is never duplicated and
    // the toolbar can never sit dimmed waiting on a challenge.
    [self ytmu_startFullFetchForVideoID:videoID force:YES from:@"retranslate"];
    // Same 45s watchdog the fetch slots use: a stream or a full fetch that
    // never reports back must not leave the toolbar dimmed forever.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!s_retranslateRunning) return;
        sendDebugLog(@"[WARN] retranslate watchdog expired, restoring toolbar");
        [self ytmu_endRetranslate:NO];
    });
}

// Single exit for the retranslate: unlatch, restore the chrome and say what
// happened. The payload itself is applied by the normal fetch path
// (updateLyrics: + the YTMULyricsDidLoad notification), so a server answer
// identical to what is on screen still ends cleanly.
- (void)ytmu_endRetranslate:(BOOL)ok {
    s_retranslateRunning = NO;
    [self ytmu_setProbing:NO];
    // The fetch paths release the slot themselves; this covers the ones that
    // died without a terminal event (a stream that never sent `done`).
    self.isLoading = NO;
    self.loadingSince = nil;
    UILabel *statusLabel = [self.tableView.tableHeaderView viewWithTag:8888];
    // Only own the status line while it still shows our marker: a long
    // translation can outrun the 45s watchdog, and by then the fetch path has
    // its own text there.
    BOOL ours = [statusLabel.text isEqualToString:@"Retranslating..."];
    if (statusLabel && (ok || ours)) statusLabel.text = ok ? @"" : @"[WARN] Retranslate failed";
}

- (void)ytmu_postJSON:(NSString *)path body:(NSDictionary *)body completion:(void (^)(NSDictionary *json, NSError *error))completion {
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@%@", YTMUApiBase(), path]];
    if (!url) {
        if (completion) completion(nil, [NSError errorWithDomain:@"YTMU" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"bad URL"}]);
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.timeoutInterval = 20.0;
    if (body) req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *res, NSError *err) {
        NSDictionary *json = nil;
        if (data && !err) json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (completion) completion(json, err);
    }] resume];
}

- (void)ytmu_getJSON:(NSString *)path completion:(void (^)(NSDictionary *json, NSError *error))completion {
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@%@", YTMUApiBase(), path]];
    if (!url) {
        if (completion) completion(nil, [NSError errorWithDomain:@"YTMU" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"bad URL"}]);
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 15.0;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *res, NSError *err) {
        NSDictionary *json = nil;
        if (data && !err) json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (completion) completion(json, err);
    }] resume];
}

- (void)ytmu_openProviderMenuFromView:(UIView *)sender {
    NSString *vid = YTMUResolveCurrentVideoID() ?: g_currentVideoID;
    if (!vid.length) {
        sendDebugLog(@"[MUSIC] provider menu: no video ID");
        return;
    }
    // Tapping early in a song: pull the provider lyrics now so the switch
    // that follows paints from RAM instead of waiting on the network.
    [self ytmu_loadProviderLyricsForVideo:vid];
    // Switch anytime: on iOS 14+ the armed UIMenu opens on tap with zero
    // re-probe, so this path only fires while unarmed (or iOS 13 fallback).
    // The menu cache is PROCESS-lifetime (see g_ytmuProviderMenuCache), so a
    // sheet closed and reopened for the same song opens the menu straight
    // from RAM -- the per-instance property used to die with the window and
    // forced a full re-probe on the first tap.
    NSDictionary *hit = YTMUProviderMenuHit(vid);
    NSArray *cached = hit[@"cands"];
    if ([cached isKindOfClass:[NSArray class]] && cached.count > 0) {
        self.providerCandidates = cached;
        NSString *saved = ([hit[@"saved"] isKindOfClass:[NSString class]]) ? hit[@"saved"] : nil;
        [self ytmu_resolveProviderIndexSaved:saved];
        [self ytmu_refreshProviderSwitcher];
        [self ytmu_showProviderMenu:cached saved:saved fromView:sender];
        return;
    }
    if (self.providerPollTimer) {
        sendDebugLog(@"[MUSIC] provider probe already running (no popup)");
        return;
    }
    [self ytmu_setProbing:YES];
    __block BOOL jwtDone = NO;
    [[YTMUTurnstileManager sharedManager] getJWTTokenWithCompletion:^(NSString *jwt) {
        if (jwtDone) return;
        jwtDone = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self ytmu_beginProviderProbeWithJWT:jwt fromView:sender];
        });
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!jwtDone) {
            jwtDone = YES;
            [self ytmu_beginProviderProbeWithJWT:nil fromView:sender];
        }
    });
}

- (void)ytmu_beginProviderProbeWithJWT:(NSString *)jwt fromView:(UIView *)sender {
    NSString *vid = YTMUResolveCurrentVideoID() ?: g_currentVideoID;
    if (!vid.length) { [self ytmu_setProbing:NO]; return; }
    NSMutableDictionary *body = [@{@"video_id": vid, @"lang": YTMUTargetLang()} mutableCopy];
    if (jwt.length) body[@"jwt"] = jwt;
    UIView *anchor = (sender && sender.window) ? sender : self.view;
    objc_setAssociatedObject(self, @selector(ytmu_openProviderMenuFromView:), anchor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self ytmu_postJSON:@"/api/lyrics/providers/start" body:body completion:^(NSDictionary *json, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *jobID = json[@"job_id"];
            if (![json[@"ok"] boolValue] || !jobID.length) {
                sendDebugLog(@"[MUSIC] provider probe start failed");
                [self ytmu_setProbing:NO];
                return;
            }
            [self ytmu_stopProviderPoll];
            self.providerJobID = jobID;
            self.providerProbeVideoID = vid;
            // No popup while probing: the provider buttons dim (see
            // ytmu_setProbing:) and the compact menu arms on them when
            // candidates land (tap to expand).
            self.providerPollTimer = [NSTimer scheduledTimerWithTimeInterval:1.2 target:self selector:@selector(ytmu_pollProviderJob:) userInfo:nil repeats:YES];
        });
    }];
}

- (void)ytmu_pollProviderJob:(NSTimer *)timer {
    if (!self.providerJobID.length) {
        [self ytmu_stopProviderPoll];
        return;
    }
    NSString *path = [NSString stringWithFormat:@"/api/lyrics/providers/status/%@", self.providerJobID];
    [self ytmu_getJSON:path completion:^(NSDictionary *json, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error || ![json[@"ok"] boolValue]) {
                [self ytmu_stopProviderPoll];
                [self ytmu_setProbing:NO];
                sendDebugLog(@"[MUSIC] provider probe poll failed");
                return;
            }
            NSString *state = json[@"state"] ?: @"";
            NSArray *cands = json[@"candidates"] ?: @[];
            if ([state isEqualToString:@"complete"] || [state isEqualToString:@"error"]) {
                [self ytmu_stopProviderPoll];
                [self ytmu_setProbing:NO];
                UIView *anchor = objc_getAssociatedObject(self, @selector(ytmu_openProviderMenuFromView:));
                id saved = json[@"saved"];
                NSString *savedName = ([saved isKindOfClass:[NSString class]]) ? saved : nil;
                if ([state isEqualToString:@"complete"]) {
                    // Pin to the video probed, not whatever is playing now:
                    // a mid-probe song change must not file candidates under
                    // the wrong video.
                    NSString *vid = self.providerProbeVideoID;
                    if (!vid.length) vid = YTMUResolveCurrentVideoID() ?: g_currentVideoID;
                    if (vid.length && [cands isKindOfClass:[NSArray class]]) {
                        if (!g_ytmuProviderMenuCache) g_ytmuProviderMenuCache = [NSMutableDictionary dictionary];
                        g_ytmuProviderMenuCache[vid] = @{@"cands": cands, @"saved": savedName ?: @""};
                    }
                    self.providerCandidates = cands;
                    [self ytmu_resolveProviderIndexSaved:savedName];
                    [self ytmu_refreshProviderSwitcher];
                    if (@available(iOS 14.0, *)) {
                        // Compact menu is live on the buttons now; UIMenu has
                        // no programmatic open, so it waits for the next tap.
                        sendDebugLog(@"[MUSIC] provider probe complete (menu ready)");
                    } else {
                        [self ytmu_showProviderMenu:cands saved:savedName fromView:anchor];
                    }
                } else {
                    sendDebugLog(@"[MUSIC] provider probe error (no popup)");
                }
            }
        });
    }];
}

- (void)ytmu_stopProviderPoll {
    [self.providerPollTimer invalidate];
    self.providerPollTimer = nil;
    self.providerJobID = nil;
}

// Arm the switcher from a provider list the server already holds in RAM.
// Every fetch/probe leaves one behind, so the menu is ready the moment a
// song starts playing -- no re-probe, no popup, and nothing new written to
// disk. dict is any payload carrying {providers, saved}.
- (void)ytmu_applyProviderMeta:(NSDictionary *)dict forVideoID:(NSString *)videoID {
    if (!videoID.length || ![dict isKindOfClass:[NSDictionary class]]) return;
    NSArray *cands = dict[@"providers"];
    if (![cands isKindOfClass:[NSArray class]] || cands.count == 0) return;
    if (!g_ytmuProviderMenuCache) g_ytmuProviderMenuCache = [NSMutableDictionary dictionary];
    id savedRaw = dict[@"saved"];
    NSString *saved = ([savedRaw isKindOfClass:[NSString class]]) ? savedRaw : @"";
    g_ytmuProviderMenuCache[videoID] = @{@"cands": cands, @"saved": saved};
    NSString *cur = YTMUResolveCurrentVideoID() ?: g_currentVideoID;
    if (!cur.length || ![cur isEqualToString:videoID]) return;  // prefetched track
    self.providerCandidates = cands;
    // The provider actually serving the lyrics wins over the stored choice.
    [self ytmu_resolveProviderIndexSaved:(self.lastProvider.length ? self.lastProvider : saved)];
    [self ytmu_refreshProviderSwitcher];
}

// One cheap RAM read: fills the switcher for a song whose lyrics came from
// the device cache (no fetch ran, so no payload carried the list).
// The provider list now rides on the stream: every `lyrics` push carries the
// `providers` key, and ytmu_handleStreamEvent calls ytmu_applyProviderMeta: on
// it. This call existed because the stream's payload did not have it, which is
// why the switcher stayed empty on the race route.
//
// Kept as a latch-only no-op for the same reason as the song-meta one: the
// panel can be re-entered for the same song.
- (void)ytmu_loadProviderMetaForVideo:(NSString *)videoID {
    if (!videoID.length) return;
    NSDictionary *hit = YTMUProviderMenuHit(videoID);
    if ([hit[@"cands"] count] > 0) {
        [self ytmu_applyProviderMeta:hit forVideoID:videoID];
        return;
    }
    self.providerMetaVideoID = videoID;
}

// Pull every provider's raw lyrics for a song, once, and park them in device
// RAM. Switching the source then paints instantly (no network, no re-race);
// the select call that follows brings the translation and caches that one
// provider. Nothing here touches the disk cache.
// Every provider's raw lyrics now arrive as the stream's `pdata` event, which
// ytmu_handleStreamEvent stores with YTMUProviderLyricsStore. Same RAM, same
// budget, no second request -- and it cannot disagree with the switcher,
// because both come from one snapshot read on the server.
- (void)ytmu_loadProviderLyricsForVideo:(NSString *)videoID {
    if (!videoID.length) return;
    if (YTMUProviderLyricsCount(videoID) > 0) return;
    self.providerDataVideoID = videoID;
}

// Point the switcher at the saved choice, else at the provider serving the
// current lyrics, else unknown (-1: no mark). Never auto-applies and never
// pretends index 0 is current when the on-screen lyrics came from elsewhere.
- (void)ytmu_resolveProviderIndexSaved:(NSString *)saved {
    NSInteger idx = -1;
    NSArray *cands = self.providerCandidates;
    if (saved.length) {
        for (NSInteger i = 0; i < cands.count; i++) {
            id p = cands[i][@"provider"];
            if ([p isKindOfClass:[NSString class]] && [p isEqualToString:saved]) { idx = i; break; }
        }
    }
    if (idx < 0 && self.lastProvider.length) {
        for (NSInteger i = 0; i < cands.count; i++) {
            id p = cands[i][@"provider"];
            if ([p isKindOfClass:[NSString class]] && [p isEqualToString:self.lastProvider]) { idx = i; break; }
        }
    }
    self.providerIndex = (idx >= 0) ? idx : -1;
}

- (void)ytmu_applyProviderAtIndex:(NSInteger)idx {
    // Swap animation: crossfade the table while the RAM copy paints, then
    // spring the switcher label + scroll back to the sung line. Reduced
    // motion keeps the instant paint.
    NSArray *cands = self.providerCandidates;
    if (idx < 0 || idx >= cands.count) return;
    id p = cands[idx][@"provider"];
    if (![p isKindOfClass:[NSString class]] || !((NSString *)p).length) return;
    self.providerIndex = idx;
    [self ytmu_refreshProviderSwitcher];
    // Paint from device RAM first (instant, untranslated), then let the select
    // call deliver the translation and cache this one provider. The RAM copy
    // is never cached: it dies with the process.
    NSArray *ramLyrics = YTMUProviderLyricsForProvider(self.loadingVideoID, (NSString *)p);
    if (ramLyrics.count > 0) {
        // Deliberately NOT g_lyricsCache / YTMULyricsCacheSave: the file cache
        // only ever holds the provider the server confirmed.
        self.currentIndex = -1;
        self.activeIndexes = nil;
        self.lastColorKey = nil;
        // Switching provider is not a live translation: this copy (and the one
        // /providers/select returns) arrives whole, so it paints whole. Without
        // this a live fetch that armed the reveal earlier in the song would
        // carry the animation over to a provider the user switched to.
        self.typewriterLive = NO;
        BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
        if (!reduceMotion) {
            [UIView transitionWithView:self.tableView duration:.28
                               options:UIViewAnimationOptionTransitionCrossDissolve
                            animations:^{ [self updateLyrics:ramLyrics]; }
                            completion:^(__unused BOOL finished) {
                [self ytmu_scrollToRow:self.currentIndex instant:NO];
            }];
            UILabel *label = self.providerSwitcherLabel;
            if (label) {
                label.transform = CGAffineTransformMakeScale(1.18, 1.18);
                label.alpha = .75;
                [UIView animateWithDuration:.45 delay:0 usingSpringWithDamping:.7 initialSpringVelocity:.4
                                    options:UIViewAnimationOptionAllowUserInteraction
                                 animations:^{
                    label.transform = CGAffineTransformIdentity;
                    label.alpha = 1;
                } completion:nil];
            }
        } else {
            [self updateLyrics:ramLyrics];
        }
    }
    [self ytmu_selectProvider:(NSString *)p];
}

- (void)ytmu_stepProvider:(UIButton *)sender {
    NSArray *cands = self.providerCandidates;
    if (cands.count < 2) return;
    NSInteger idx = self.providerIndex;
    if (idx < 0) idx = 0;
    idx = (idx + sender.tag + cands.count) % cands.count;
    sendDebugLog([NSString stringWithFormat:@"[MUSIC] provider step -> %ld/%lu", (long)idx + 1, (unsigned long)cands.count]);
    [self ytmu_applyProviderAtIndex:idx];
}

// Stepper press feedback: [<] and [>] widen into a filled pill while held
// and spring back on release/cancel. Transform-based so the next layout pass
// (which owns the frames) can never cut the animation short.
- (void)ytmu_wireStepperPress:(UIButton *)button {
    if (!button) return;
    button.layer.masksToBounds = YES;
    [button addTarget:self action:@selector(ytmu_stepperPressIn:)
     forControlEvents:UIControlEventTouchDown];
    [button addTarget:self action:@selector(ytmu_stepperPressOut:)
     forControlEvents:UIControlEventTouchUpInside];
    [button addTarget:self action:@selector(ytmu_stepperPressOut:)
     forControlEvents:UIControlEventTouchUpOutside];
    [button addTarget:self action:@selector(ytmu_stepperPressOut:)
     forControlEvents:UIControlEventTouchCancel];
    [button addTarget:self action:@selector(ytmu_stepperPressOut:)
     forControlEvents:UIControlEventTouchDragExit];
}

- (void)ytmu_stepperPressIn:(UIButton *)button {
    if (!button) return;
    CGFloat h = MAX(button.bounds.size.height, 1.0);
    // z-order outside the animation block: it must snap, not fade.
    button.layer.zPosition = 20;
    UIColor *pill = YTMULyricInk(0.22, 0.22, self.view);
    [UIView animateWithDuration:0.16 delay:0
        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
        animations:^{
            button.transform = CGAffineTransformMakeScale(1.34, 1.14);
            button.layer.cornerRadius = h / 2.0;
            button.backgroundColor = pill;
        } completion:nil];
}

- (void)ytmu_stepperPressOut:(UIButton *)button {
    if (!button) return;
    [UIView animateWithDuration:0.36 delay:0
        usingSpringWithDamping:0.6 initialSpringVelocity:0.7
        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
        animations:^{
            button.transform = CGAffineTransformIdentity;
            button.backgroundColor = [UIColor clearColor];
        } completion:^(BOOL finished) {
            button.layer.cornerRadius = 0;
            button.layer.zPosition = 0;
        }];
}

// Tier of the provider serving the current lyrics (better-lyrics dock
// trigger shows the current sync-type icon): last-serving match first,
// then the switcher index, then best-first. Nil when nothing is known.
- (NSString *)ytmu_currentTier {
    NSArray *cands = self.providerCandidates;
    if (![cands isKindOfClass:[NSArray class]] || cands.count == 0) return nil;
    for (NSDictionary *c in cands) {
        if (![c isKindOfClass:[NSDictionary class]]) continue;
        id p = c[@"provider"];
        if (self.lastProvider.length && [p isKindOfClass:[NSString class]] && [p isEqualToString:self.lastProvider]) {
            id t = c[@"tier"];
            return ([t isKindOfClass:[NSString class]] && ((NSString *)t).length) ? t : @"plain";
        }
    }
    NSDictionary *cur = nil;
    if (self.providerIndex >= 0 && self.providerIndex < (NSInteger)cands.count) cur = cands[self.providerIndex];
    else cur = cands[0];
    if (![cur isKindOfClass:[NSDictionary class]]) return @"plain";
    id t = cur[@"tier"];
    return ([t isKindOfClass:[NSString class]] && ((NSString *)t).length) ? t : @"plain";
}

// Compact anchored provider menu (Image-1 style, iOS 14+): rows carry the
// provider name + tier icon in better-lyrics sync colors, with the detail
// (index, tier, line count) as subtitle, current row checked, auto row on
// top. iOS 13 falls back to ytmu_showProviderMenu's sheet.
- (UIMenu *)ytmu_providerMenu {
    NSArray *cands = self.providerCandidates;
    if (![cands isKindOfClass:[NSArray class]] || cands.count == 0) return nil;
    __weak typeof(self) weakSelf = self;
    NSMutableArray *rows = [NSMutableArray array];
    UIImage *autoImg = nil;
    if (@available(iOS 13.0, *)) autoImg = [UIImage systemImageNamed:@"sparkles"];
    UIAction *autoAction = [UIAction actionWithTitle:@"Best available (auto)" image:autoImg identifier:nil handler:^(__unused UIAction *a) {
        [weakSelf forceReloadLyrics];
    }];
    autoAction.state = (self.providerIndex < 0) ? UIMenuElementStateOn : UIMenuElementStateOff;
    [rows addObject:autoAction];
    for (NSInteger i = 0; i < (NSInteger)cands.count; i++) {
        NSDictionary *c = cands[i];
        if (![c isKindOfClass:[NSDictionary class]]) continue;
        NSString *prov = c[@"provider"];
        if (![prov isKindOfClass:[NSString class]] || !prov.length) continue;
        NSString *tier = ([c[@"tier"] isKindOfClass:[NSString class]]) ? c[@"tier"] : @"";
        NSInteger lines = [c[@"lines"] integerValue];
        NSInteger rowIdx = i;
        UIAction *a = [UIAction actionWithTitle:prov image:YTMUTierIcon(tier, 18) identifier:nil handler:^(__unused UIAction *act) {
            [weakSelf ytmu_applyProviderAtIndex:rowIdx];
        }];
        a.state = (i == self.providerIndex) ? UIMenuElementStateOn : UIMenuElementStateOff;
        if (@available(iOS 15.0, *)) {
            a.subtitle = [NSString stringWithFormat:@"%ld/%lu · %@ · %ld lines%@",
                (long)i + 1, (unsigned long)cands.count, tier.length ? tier : @"?", (long)lines,
                YTMUProviderDelayText(cands, i)];
        }
        [rows addObject:a];
    }
    return [UIMenu menuWithTitle:@"" children:rows];
}

- (void)ytmu_refreshProviderSwitcher {
    NSArray *cands = self.providerCandidates;
    NSString *name = nil;
    if (self.providerIndex >= 0 && self.providerIndex < cands.count) {
        id p = cands[self.providerIndex][@"provider"];
        if ([p isKindOfClass:[NSString class]]) name = p;
    }
    if (self.providerSwitcherLabel) {
        if (name.length && cands.count > 0) {
            self.providerSwitcherLabel.text = [NSString stringWithFormat:@"%@ %ld/%lu", name, (long)self.providerIndex + 1, (unsigned long)cands.count];
        } else if (name.length) {
            self.providerSwitcherLabel.text = name;
        } else {
            self.providerSwitcherLabel.text = @"—";
        }
    }
    BOOL multi = cands.count > 1;
    self.providerPrevButton.enabled = multi;
    self.providerNextButton.enabled = multi;
    self.providerPrevButton.alpha = multi ? 1.0 : 0.4;
    self.providerNextButton.alpha = multi ? 1.0 : 0.4;
    // Collapsed trigger: current tier icon (better-lyrics dock style).
    NSString *tier = [self ytmu_currentTier];
    UIImage *tierIcon = tier ? YTMUTierIcon(tier, 20) : nil;
    if (tierIcon) {
        [self.headerMenuButton setImage:tierIcon forState:UIControlStateNormal];
        [self.landscapeProviderButton setImage:tierIcon forState:UIControlStateNormal];
    } else if (@available(iOS 13.0, *)) {
        UIImage *listImg = [UIImage systemImageNamed:@"list.bullet"];
        if (listImg) {
            [self.headerMenuButton setImage:listImg forState:UIControlStateNormal];
            [self.landscapeProviderButton setImage:listImg forState:UIControlStateNormal];
        }
    }
    // Compact anchored menu (iOS 14+); tap expands it, so the touchUpInside
    // probe path only fires while no candidates are known.
    if (@available(iOS 14.0, *)) {
        UIMenu *menu = [self ytmu_providerMenu];
        self.headerMenuButton.menu = menu;
        self.headerMenuButton.showsMenuAsPrimaryAction = (menu != nil);
        self.landscapeProviderButton.menu = menu;
        self.landscapeProviderButton.showsMenuAsPrimaryAction = (menu != nil);
    }
}

- (void)ytmu_setProbing:(BOOL)probing {
    CGFloat a = probing ? 0.45 : 1.0;
    self.headerMenuButton.alpha = a;
    self.headerMenuButton.enabled = !probing;
    self.landscapeProviderButton.alpha = a;
    self.landscapeProviderButton.enabled = !probing;
    self.landscapeReloadButton.alpha = a;
    self.providerPrevButton.enabled = !probing;
    self.providerNextButton.enabled = !probing;
    UIButton *retranslate = YTMURetranslateButton(self.landscapeToolbar);
    if (retranslate) {
        retranslate.alpha = a;
        retranslate.enabled = !probing;
    }
    if (self.providerSwitcherLabel && probing) self.providerSwitcherLabel.text = @"…";
    if (!probing) [self ytmu_refreshProviderSwitcher];
}

- (void)ytmu_showProviderMenu:(NSArray *)candidates saved:(NSString *)saved fromView:(UIView *)sender {
    NSString *vid = YTMUResolveCurrentVideoID() ?: g_currentVideoID;
    UIAlertController *menu = [UIAlertController alertControllerWithTitle:@"Lyrics providers" message:vid preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSInteger i = 0; i < candidates.count; i++) {
        NSDictionary *c = candidates[i];
        if (![c isKindOfClass:[NSDictionary class]]) continue;
        NSString *prov = c[@"provider"];
        if (![prov isKindOfClass:[NSString class]] || !prov.length) continue;
        NSString *tier = ([c[@"tier"] isKindOfClass:[NSString class]]) ? c[@"tier"] : @"";
        NSInteger lines = [c[@"lines"] integerValue];
        BOOL isCurrent = (i == self.providerIndex);
        BOOL isSaved = (saved.length > 0 && [prov isEqualToString:saved]);
        NSString *title = [NSString stringWithFormat:@"%@%@%ld/%lu %@ — %@ · %ld lines%@",
            isCurrent ? @"[>] " : @"", isSaved ? @"[saved] " : @"",
            (long)i + 1, (unsigned long)candidates.count, prov, tier, (long)lines,
            YTMUProviderDelayText(candidates, i)];
        NSInteger rowIdx = i;
        [menu addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self ytmu_applyProviderAtIndex:rowIdx];
        }]];
    }
    [menu addAction:[UIAlertAction actionWithTitle:@"Best available (auto)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self forceReloadLyrics];
    }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleCancel handler:nil]];
    UIPopoverPresentationController *pop = menu.popoverPresentationController;
    if (pop) {
        UIView *anchor = (sender && sender.window) ? sender : self.view;
        pop.sourceView = anchor;
        pop.sourceRect = anchor.bounds;
        pop.permittedArrowDirections = UIPopoverArrowDirectionAny;
    }
    [self presentViewController:menu animated:YES completion:nil];
}

- (void)ytmu_selectProvider:(NSString *)provider {
    NSString *vid = YTMUResolveCurrentVideoID() ?: g_currentVideoID;
    if (!vid.length || !provider.length) return;
    // Remember the pre-apply index so a failed round-trip can put the
    // switcher back instead of advertising lyrics that never loaded.
    NSInteger prevIndex = self.providerIndex;
    NSDictionary *body = @{@"video_id": vid, @"lang": YTMUTargetLang(), @"provider": provider};
    [self ytmu_postJSON:@"/api/lyrics/providers/select" body:body completion:^(NSDictionary *json, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSDictionary *data = json[@"data"];
            NSArray *lyrics = data[@"lyrics"];
            if ([json[@"ok"] boolValue] && [lyrics isKindOfClass:[NSArray class]] && lyrics.count > 0) {
                if (!g_lyricsCache) g_lyricsCache = [[NSMutableDictionary alloc] init];
                g_lyricsCache[vid] = lyrics;
                YTMULyricsCacheSave(vid, lyrics);
                // Only adopt the id this select was issued for while it is still
                // the song on screen: writing it back unconditionally rolled
                // loadingVideoID back to the previous video after a song skip,
                // which is what let the OLD song's artwork answer through the
                // guard in ytmu_applyArtworkImage:forVideoID:.
                NSString *curVideo = YTMUResolveCurrentVideoID() ?: g_currentVideoID;
                if (!curVideo.length || [vid isEqualToString:curVideo]) {
                    self.loadingVideoID = vid;
                }
                self.isLoading = NO;
                self.lastProvider = provider;
                id s = data[@"song"], a = data[@"artist"];
                if ([s isKindOfClass:[NSString class]] && ((NSString *)s).length) self.lastSongTitle = s;
                if ([a isKindOfClass:[NSString class]] && ((NSString *)a).length) self.lastSongArtist = a;
                for (NSInteger i = 0; i < self.providerCandidates.count; i++) {
                    id p = self.providerCandidates[i][@"provider"];
                    if ([p isKindOfClass:[NSString class]] && [p isEqualToString:provider]) { self.providerIndex = i; break; }
                }
                [self ytmu_refreshProviderSwitcher];
                UILabel *statusLabel = [self.tableView.tableHeaderView viewWithTag:8888];
                if (statusLabel) statusLabel.text = @"";
                // Same reasoning as the RAM paint above: /providers/select
                // returns a finished, translated payload, never a live one.
                self.typewriterLive = NO;
                [self updateLyrics:lyrics];
                [[NSNotificationCenter defaultCenter] postNotificationName:@"YTMULyricsDidLoad" object:vid userInfo:@{@"lyrics": lyrics}];
                sendDebugLog([NSString stringWithFormat:@"[MUSIC] provider selected: %@", provider]);
            } else {
                self.providerIndex = prevIndex;
                [self ytmu_refreshProviderSwitcher];
                sendDebugLog([NSString stringWithFormat:@"[MUSIC] provider select failed: %@", provider]);
            }
        });
    }];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    CGFloat W = self.view.bounds.size.width;
    CGFloat H = self.view.bounds.size.height;
    BOOL landscape = (W > H);
    // Gap between the album column and the lyrics table, mirrored on the
    // right edge. Declared here because the toolbar's max width uses it too.
    const CGFloat kLyricsGap = 24.0;

    if (landscape) {
        // --- Landscape, Image-2 style: fullscreen ambient blur, floating
        // album card left, lyrics right, minimal transport, toolbar.
        self.artworkImageView.hidden = NO;
        self.blurView.hidden = NO;
        self.darkOverlay.hidden = NO;
        [self ytmu_applyLandscapeTheme];

        // Show landscape chrome (right panel stays hidden: no seam by design)
        self.landscapeArtPanel.hidden = NO;
        self.landscapeRightPanel.hidden = YES;
        self.landscapeInfoPanel.hidden = NO;
        self.landscapeExitButton.hidden = NO;
        self.landscapeToolbar.hidden = NO;
        // The merged bottom row belongs to portrait; the info panel is
        // reframed as the landscape left column below, so anything left
        // visible from a portrait pass would float over it.
        if (self.mergedVolumeView) self.mergedVolumeView.hidden = YES;
        if (self.mergedQueueButton) self.mergedQueueButton.hidden = YES;
        if (self.mergedLyricButton) self.mergedLyricButton.hidden = YES;
        if (self.mergedSingButton) self.mergedSingButton.hidden = YES;
        UIView *volLowIconL = [self.landscapeInfoPanel viewWithTag:kYTMUMergedVolumeLowIconTag];
        if (volLowIconL) volLowIconL.hidden = YES;
        UIView *volHighIconL = [self.landscapeInfoPanel viewWithTag:kYTMUMergedVolumeHighIconTag];
        if (volHighIconL) volHighIconL.hidden = YES;
        // One close affordance per configuration: in landscape that is
        // landscapeExitButton, so the portrait header's "X" and its menu button
        // (which sat on top of the exit button) both step aside. They are
        // hidden, not removed -- the portrait branch brings them back.
        [self ytmu_applyHeaderButtonsForLandscape:YES];

        // Sync artwork image whenever it changes
        if (self.artworkImageView.image) {
            YTMUSetThumbnailImage(self.landscapeArtImageView, self.artworkImageView.image);
            // Cached/file path bypasses loadArtwork: still sample it (cheap;
            // no-ops when the bright/dark bucket is unchanged).
            [self ytmu_probeArtworkBrightness:self.artworkImageView.image];
        }

        CGFloat safeTop = 0, safeBottom = 0, safeLeft = 0;
        if (@available(iOS 11.0, *)) {
            safeTop = self.view.safeAreaInsets.top;
            safeBottom = self.view.safeAreaInsets.bottom;
            safeLeft = self.view.safeAreaInsets.left;
        }
        // Narrow left column like the reference: ~30%, clamped.
        CGFloat leftW = roundf(MIN(MAX(W * 0.30f, 260.0f), 360.0f));
        CGFloat rightW = W - leftW;
        self.landscapeArtPanel.frame = CGRectMake(0, 0, leftW, H);

        // Album card: square, rounded, floating with shadow.
        //
        // The gutter follows the safe area, because the left column is not always
        // the safe side. In landscape the notch is on the LEFT on a phone whose
        // home button is on the right, and a fixed 16pt put the artwork straight
        // under it. safeAreaInsets.left is 0 when the notch is on the other side,
        // so this costs nothing in the usual case and insets only when it has to.
        CGFloat colX = MAX(16.0, safeLeft + 10.0);
        CGFloat colW = leftW - colX - 16.0;
        CGFloat artS = colW;
        CGFloat colH = artS + 10.0 + 20.0 + 2.0 + 16.0 + 8.0 + 12.0 + 4.0 + 8.0 + 48.0;
        CGFloat artY = floor((H - colH) / 2.0);
        if (artY < safeTop + 8.0) artY = safeTop + 8.0;
        CGRect artFrame = CGRectMake(colX, artY, artS, artS);
        self.landscapeArtImageView.frame = artFrame;
        self.landscapeArtImageView.contentMode = UIViewContentModeScaleAspectFill;
        self.landscapeArtImageView.layer.cornerRadius = 10;
        self.landscapeArtImageView.layer.masksToBounds = YES;
        UIView *artShadow = [self.landscapeArtPanel viewWithTag:7104];
        if (!artShadow) {
            artShadow = [[UIView alloc] init];
            artShadow.tag = 7104;
            artShadow.backgroundColor = [UIColor blackColor];
            artShadow.userInteractionEnabled = NO;
            [self.landscapeArtPanel insertSubview:artShadow belowSubview:self.landscapeArtImageView];
        }
        artShadow.frame = artFrame;
        artShadow.layer.cornerRadius = 10;
        artShadow.layer.shadowColor = [[UIColor blackColor] CGColor];
        artShadow.layer.shadowOpacity = 0.35;
        artShadow.layer.shadowRadius = 14;
        artShadow.layer.shadowOffset = CGSizeMake(0, 8);

        // Title / artist under the card.
        self.landscapeInfoPanel.frame = CGRectMake(colX, artY + artS + 10.0, colW, colH - artS - 10.0);
        self.landscapeTitleLabel.frame = CGRectMake(0, 0, colW, 20);
        self.landscapeArtistLabel.frame = CGRectMake(0, 22, colW, 16);

        // Time labels + thin progress bar + knob.
        CGFloat timesY = 44;
        self.landscapeElapsedLabel.frame = CGRectMake(0, timesY, 64, 16);
        self.landscapeTotalLabel.frame = CGRectMake(colW - 64, timesY, 64, 16);
        CGFloat barY = timesY + 18;
        self.landscapeProgressTrack.frame = CGRectMake(0, barY, colW, kYTMUSeekTrackHeight);
        CGFloat progress = 0;
        CGFloat totalTime = 0;
        CGFloat curTime = 0;
        if (g_activePlayer && [g_activePlayer respondsToSelector:@selector(currentVideoTotalMediaTime)]) {
            totalTime = g_activePlayer.currentVideoTotalMediaTime;
            curTime = g_activePlayer.currentVideoMediaTime;
            if (totalTime > 0) progress = (CGFloat)(curTime / totalTime);
        }
        if (progress < 0) progress = 0;
        if (progress > 1) progress = 1;
        CGFloat trackW = self.landscapeProgressTrack.bounds.size.width;
        CGFloat fillW = floor(trackW * progress);
        self.landscapeProgressFill.frame = CGRectMake(0, 0, fillW, kYTMUSeekTrackHeight);
        self.landscapeElapsedLabel.text = [self ytmu_formatTime:curTime];
        self.landscapeTotalLabel.text = [self ytmu_formatTime:totalTime];
        CGFloat knobS = kYTMUSeekKnobSize;
        CGFloat knobX = fillW - knobS / 2.0;
        if (knobX < 0) knobX = 0;
        if (knobX > trackW - knobS) knobX = trackW - knobS;
        self.landscapeProgressKnob.frame = CGRectMake(knobX, barY + (kYTMUSeekTrackHeight - knobS) / 2.0, knobS, knobS);

        // Centered minimal transport: bare prev/play/next glyphs, all in
        // 44pt frames (play glyph 28pt, prev/next 24pt -- ses_sizes).
        CGFloat tY = barY + 14;
        CGFloat iconS = 44, playD = 44, tGap = 24;
        CGFloat totalBtnW = iconS + playD + iconS + tGap * 2;
        CGFloat btnX0 = floor((colW - totalBtnW) / 2.0);
        self.landscapePrevButton.frame = CGRectMake(btnX0, tY, iconS, iconS);
        self.landscapePlayButton.frame = CGRectMake(btnX0 + iconS + tGap, tY, playD, playD);
        self.landscapeNextButton.frame = CGRectMake(btnX0 + iconS + tGap + playD + tGap, tY, iconS, iconS);
        self.landscapePlayButton.layer.cornerRadius = playD / 2.0;

        // Top-right exit circle.
        CGFloat exitTop = (safeTop > 0 ? safeTop + 6.0 : 12.0);
        CGFloat exitS = 32;
        self.landscapeExitButton.frame = CGRectMake(W - exitS - 12.0, exitTop, exitS, exitS);
        self.landscapeExitButton.layer.cornerRadius = exitS / 2.0;

        // Bottom-right floating toolbar: provider switcher ([<][list][name
        // i/n][>]) + reload + retranslate. Six controls on one pill, so the
        // paddings are tight; the name label is what gives first when the
        // screen is too narrow for the full pill (never a second row, never
        // an unreachable control).
        CGFloat toolBtnS = 32, toolSmallS = 28, toolLabelW = 84, toolPad = 3, toolGap = 3;
        CGFloat toolFixed = toolPad * 2 + 2 + toolGap * 7 + toolBtnS * 5 + toolSmallS * 2;
        CGFloat toolMax = MAX(160.0, W - (leftW + kLyricsGap) - 16.0);
        if (toolLabelW > toolMax - toolFixed) toolLabelW = MAX(0.0, toolMax - toolFixed);
        CGFloat toolW = toolFixed + toolLabelW;
        CGFloat toolH = toolBtnS + 6;
        CGFloat yBig = floor((toolH - toolBtnS) / 2.0);
        CGFloat ySmall = floor((toolH - toolSmallS) / 2.0);
        CGFloat toolY = H - safeBottom - toolH - 12.0;
        self.landscapeToolbar.frame = CGRectMake(W - toolW - 16.0, toolY, toolW, toolH);
        self.landscapeToolbar.layer.cornerRadius = toolH / 2.0;
        CGFloat tx = toolPad + 2;
        self.providerPrevButton.frame = CGRectMake(tx, ySmall, toolSmallS, toolSmallS); tx += toolSmallS + toolGap;
        self.landscapeProviderButton.frame = CGRectMake(tx, yBig, toolBtnS, toolBtnS); tx += toolBtnS + toolGap;
        self.providerNextButton.frame = CGRectMake(tx, ySmall, toolSmallS, toolSmallS); tx += toolSmallS + toolGap;
        self.providerSwitcherLabel.frame = CGRectMake(tx, yBig, toolLabelW, toolBtnS); tx += toolLabelW + toolGap;
        self.landscapeReloadButton.frame = CGRectMake(tx, yBig, toolBtnS, toolBtnS); tx += toolBtnS + toolGap;
        UIButton *retranslate = YTMURetranslateButton(self.landscapeToolbar);
        if (retranslate) retranslate.frame = CGRectMake(tx, yBig, toolBtnS, toolBtnS);
        tx += toolBtnS + toolGap;
        self.landscapeTapticButton.frame = CGRectMake(tx, yBig, toolBtnS, toolBtnS); tx += toolBtnS + toolGap;
        self.landscapeSingButton.frame = CGRectMake(tx, yBig, toolBtnS, toolBtnS);

        // Keep title/artist fresh
        [self ytmu_updateLandscapeMetadata];

        // tableView floats on the ambient blur, right of the column, with a
        // gutter on BOTH sides so the lyrics never crowd the album card or the
        // screen edge (the cell adds its own gutter on top of this one).
        CGFloat lyricsGap = kLyricsGap;
        self.tableView.frame = CGRectMake(leftW + lyricsGap, 0, MAX(80.0, rightW - lyricsGap * 2.0), H);
        // The row is narrower here than in portrait, so the fitted size has to be
        // re-fitted or a line that needed two rows there needs three here.
        [self ytmu_refitFontSizeForCurrentWidth];
        [self.view bringSubviewToFront:self.landscapeArtPanel];
        [self.view bringSubviewToFront:self.tableView];
        [self.view bringSubviewToFront:self.fpsLabel];
        [self.view bringSubviewToFront:self.landscapeToolbar];
        [self.view bringSubviewToFront:self.landscapeExitButton];
        [self.landscapeArtPanel bringSubviewToFront:self.landscapeInfoPanel];
        self.landscapeArtPanel.userInteractionEnabled = YES;
        self.landscapeInfoPanel.userInteractionEnabled = YES;
        // YT re-shows the panel's own header whenever it lays the panel out, so
        // the embedded case re-asserts on every pass (this is also the first
        // pass after a rotation, before the first tick).
        [self ytmu_assertOnTop];

        // Smaller bottom inset in landscape (less scroll space needed), PLUS the
        // toolbar's own band. The toolbar floats INSIDE the table's frame, so
        // without this a line can end up underneath it -- the device screenshots
        // had a translation row drawn straight through the provider pill. The
        // extra room also absorbs the table under-reporting its contentSize while
        // self-sizing rows are still being measured, which lets the scroll run
        // past where the clamp thinks the end is.
        CGFloat bottomPad = MAX(120.0, H * 0.30f) + toolH + 12.0 + safeBottom;
        UIEdgeInsets current = self.tableView.contentInset;
        CGFloat topPad = MAX(28.0, safeTop + 12.0);
        if (fabs(current.bottom - bottomPad) > 1.0 || fabs(current.top - topPad) > 1.0) {
            self.tableView.contentInset = UIEdgeInsetsMake(topPad, 0, bottomPad, 0);
            self.tableView.scrollIndicatorInsets = UIEdgeInsetsMake(topPad, 0, bottomPad, 0);
        }
        UIView *footer = self.tableView.tableFooterView;
        if (!footer || fabs(footer.frame.size.height - bottomPad) > 1.0) {
            UIView *f = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, bottomPad)];
            f.backgroundColor = [UIColor clearColor];
            self.tableView.tableFooterView = f;
        }
    } else {
        // --- Portrait: full-screen blurred artwork background ---
        self.artworkImageView.hidden = NO;
        self.blurView.hidden = NO;
        self.darkOverlay.hidden = NO;
        self.landscapeRightPanel.hidden = YES;
        self.landscapeExitButton.hidden = YES;
        self.landscapeToolbar.hidden = YES;
        // Back to the portrait sheet chrome: the header's own "X" and menu
        // button are the single close affordance here.
        [self ytmu_applyHeaderButtonsForLandscape:NO];

        // Merged portrait (Vitrine, screenshot-verified layout): when this
        // instance was presented fullscreen by the lyrics-glass fallback,
        // the SAME page carries a small cover + title/artist at the top,
        // the lyrics in the middle, and the progress bar + transport at the
        // bottom -- one page, controls always visible, no separate sheet.
        // Reuses the landscape chrome views (already wired with their
        // targets); only frames differ. Any other portrait instance keeps
        // the stock full-bounds table exactly as before.
        // Always trigger the merged layout in portrait when lyrics glass
        // is on: the fullscreen modal fallback AND the embedded panel
        // instance while it is actually on screen. Gating on the modal
        // style alone made it fire only when YT's panel path failed.
        // Hosted counts from the first frame, before any fade: gating on
        // view.alpha > .05 meant the opening layout pass ran the
        // non-merged branch, leaving the table header (status label
        // "Waiting...") and full-bounds table on screen until alpha
        // crossed the threshold and the layout jumped.
        // Legacy instances only: the merged page itself is
        // YTMUMergedLyricsView now, never this controller. An embedded
        // panel instance on screen with the glass on still takes the
        // merged layout inside YT's panel.
        BOOL mergedPortrait = YTMULGFeatureEnabled(@"lyricsV2Enabled")
            && ((self.isModal && self.modalPresentationStyle == UIModalPresentationFullScreen)
                || (!self.isModal && self.view.window && !self.view.hidden && self.view.alpha > .05));
        CGFloat mergedTop = 0, mergedBottom = 0;
        if (mergedPortrait) {
            CGFloat safeTopP = 0, safeBottomP = 0;
            if (@available(iOS 11.0, *)) {
                safeTopP = self.view.safeAreaInsets.top;
                safeBottomP = self.view.safeAreaInsets.bottom;
                // Hosted inside the watch view, our own safe area can
                // read 0 while the status bar still overlays the page
                // (the time pill sat on the thumbnail). The window's
                // inset, converted into our coordinates, is the floor.
                if (self.view.window) {
                    CGRect inWindow = [self.view convertRect:self.view.bounds toView:nil];
                    CGFloat windowSafeTop = self.view.window.safeAreaInsets.top
                        - CGRectGetMinY(inWindow);
                    if (windowSafeTop > safeTopP) safeTopP = windowSafeTop;
                }
            }
            self.landscapeArtPanel.hidden = NO;
            self.landscapeInfoPanel.hidden = NO;
            if (self.artworkImageView.image) {
                YTMUSetThumbnailImage(self.landscapeArtImageView, self.artworkImageView.image);
                [self ytmu_probeArtworkBrightness:self.artworkImageView.image];
            }
            CGFloat margin = 16;
            CGFloat coverS = 72;
            CGFloat coverY = safeTopP + 10;
            // The landscape panel views live in self.view coordinates only
            // in landscape; in portrait their frames above were landscape
            // left-column values (Build 510: transport pushed offscreen).
            // Frame every merged element explicitly in portrait space and
            // keep the transport inside the bottom safe area.
            self.landscapeArtPanel.frame = self.view.bounds;
            self.landscapeArtImageView.frame = CGRectMake(margin, coverY, coverS, coverS);
            self.landscapeArtImageView.contentMode = UIViewContentModeScaleAspectFill;
            self.landscapeArtImageView.layer.cornerRadius = 10;
            self.landscapeArtImageView.layer.masksToBounds = YES;
            self.landscapeArtImageView.clipsToBounds = YES;
            [self ytmu_updateLandscapeMetadata];
            CGFloat infoX = margin + coverS + 12;
            CGFloat infoY = coverY + 2;
            // The info panel spans the WHOLE view in merged portrait, so
            // every child's frame below is in view coordinates. The old
            // 48pt-high panel at the top drew its overflow children
            // (masksToBounds is NO) but UIKit hit-testing never reaches
            // a subview outside its parent's bounds: the transport,
            // progress and volume stack at the bottom were visible yet
            // untappable, and the play button read as cut off at the
            // screen edge (Build 512 screenshot). Full bounds fixes
            // drawing and hit-testing with the same frames. The
            // landscape branch reframes the panel itself every pass, so
            // sharing the views stays safe.
            self.landscapeInfoPanel.frame = self.view.bounds;
            self.landscapeInfoPanel.userInteractionEnabled = YES;
            CGFloat titleW = MAX(0., W - infoX - margin - 44);
            self.landscapeTitleLabel.frame = CGRectMake(infoX, infoY, titleW, 22);
            self.landscapeArtistLabel.frame = CGRectMake(infoX, infoY + 24, titleW, 16);

            // Fixed close for the merged page (Apple Music chevron
            // spot, top-right here next to the small cover): the header
            // X lives inside the scrolling table and is gone as soon as
            // the lyrics scroll to the sung line -- that was the
            // missing close button in the Build 512 screenshot.
            self.landscapeExitButton.hidden = NO;
            self.landscapeExitButton.frame = CGRectMake(W - margin - 32, coverY, 32, 32);
            self.landscapeExitButton.layer.cornerRadius = 16;
            UIButton *headerClose = YTMUHeaderCloseButton(self.tableView.tableHeaderView);
            if (headerClose) headerClose.hidden = YES;
            // The whole table-header chrome (X, provider menu, Sing/
            // Taptic stream toggles, status label) scrolls with the
            // table and reads as foreign UI inside the merged page
            // (Build 517 screenshot: a second X row under the title).
            // The merged page's own controls replace all of it; the
            // landscape toolbar keeps provider access in landscape.
            if (self.headerMenuButton) self.headerMenuButton.hidden = YES;
            if (self.tapticStreamButton) self.tapticStreamButton.hidden = YES;
            if (self.singStreamButton) self.singStreamButton.hidden = YES;
            UIView *hdrStatus = [self.tableView.tableHeaderView viewWithTag:8888];
            if (hdrStatus) hdrStatus.hidden = YES;
            // Brute force as well (538 screenshot still showed a stray X
            // in the header band): nothing interactive or textual in the
            // table header belongs on the merged page.
            for (UIView *sub in self.tableView.tableHeaderView.subviews) {
                if ([sub isKindOfClass:[UIControl class]] || [sub isKindOfClass:[UILabel class]]) sub.hidden = YES;
            }
            // And the band itself: the 22:14 dump shows the tag-8889 X
            // still visible while every sibling hid, so per-view hides
            // are not sufficient on this instance -- take the whole
            // header view down in merged layout.
            if (self.tableView.tableHeaderView) self.tableView.tableHeaderView.hidden = YES;
            UIView *grabber = YTMUGrabberView(self.view);
            if (grabber) grabber.hidden = YES;
            if (safeBottomP == 0 && self.view.window) {
                safeBottomP = self.view.window.safeAreaInsets.bottom;
            }
            // Play is a 44pt frame with a 28pt glyph (ses_sizes), not the
            // old 52pt frame that made pause tower over prev/next; the
            // saved height goes into the gaps around the transport capsule
            // so it stops crowding the seek bar above and volume below.
            CGFloat iconS = 44, playD = 44, tGap = 34;
            CGFloat transH = playD;
            CGFloat volH = 26;
            CGFloat bottomRowH = 44;
            CGFloat needBottom = transH + 18 + volH + 12 + bottomRowH + 20;
            CGFloat transY = MAX(coverY + coverS + 44, H - safeBottomP - needBottom);
            CGFloat totalBtnW = iconS + playD + iconS + tGap * 2;
            CGFloat btnX0 = floor((W - totalBtnW) / 2.0);
            self.landscapePrevButton.frame = CGRectMake(btnX0, transY, iconS, iconS);
            self.landscapePlayButton.frame = CGRectMake(btnX0 + iconS + tGap, transY, playD, playD);
            self.landscapeNextButton.frame = CGRectMake(btnX0 + iconS + tGap + playD + tGap, transY, iconS, iconS);
            self.landscapePlayButton.layer.cornerRadius = playD / 2.0;

            CGFloat trackW = W - margin * 2;
            CGFloat trackY = transY - 30;
            CGFloat timesY = trackY - 20;
            self.landscapeElapsedLabel.frame = CGRectMake(margin, timesY, 64, 16);
            self.landscapeTotalLabel.frame = CGRectMake(W - margin - 64, timesY, 64, 16);
            self.landscapeProgressTrack.frame = CGRectMake(margin, trackY, trackW, kYTMUSeekTrackHeight);
            [self ytmu_applySeekColors];
            CGFloat prog = 0, tot = 0, cur = 0;
            if (g_activePlayer && [g_activePlayer respondsToSelector:@selector(currentVideoTotalMediaTime)]) {
                tot = g_activePlayer.currentVideoTotalMediaTime;
                cur = MAX(0., g_activePlayer.currentVideoMediaTime - YTMUSingRenderLeadSeconds());
                if (tot > 0) prog = (CGFloat)(cur / tot);
            }
            prog = MIN(1., MAX(0., prog));
            CGFloat fillW = floor(trackW * prog);
            self.landscapeProgressFill.frame = CGRectMake(0, 0, fillW, kYTMUSeekTrackHeight);
            self.landscapeElapsedLabel.text = [self ytmu_formatTime:cur];
            self.landscapeTotalLabel.text = [self ytmu_formatTime:tot];
            CGFloat knobS = kYTMUSeekKnobSize;
            CGFloat knobX = MIN(MAX(fillW - knobS / 2.0, 0), MAX(0., trackW - knobS));
            self.landscapeProgressKnob.frame = CGRectMake(margin + knobX, trackY + (kYTMUSeekTrackHeight - knobS) / 2.0, knobS, knobS);

            // Apple Music bottom stack under transport: speaker glyph,
            // quiet volume slider, speaker glyph, then the lyric-mode /
            // Sing / queue row. No glass pill behind the slider any more
            // (LyricsLiquidGlassV2 dropped it): the pill outline around a
            // pill track was the double layer, and the icons now say what
            // the slider is without a container.
            CGFloat volY = transY + transH + 18;
            CGFloat volIconS = 20, volIconGap = 8;
            self.mergedVolumeView.hidden = NO;
            self.mergedVolumeView.frame = CGRectMake(margin + volIconS + volIconGap, volY,
                                                     trackW - (volIconS + volIconGap) * 2, volH);
            UIView *volLowIcon = [self.landscapeInfoPanel viewWithTag:kYTMUMergedVolumeLowIconTag];
            UIView *volHighIcon = [self.landscapeInfoPanel viewWithTag:kYTMUMergedVolumeHighIconTag];
            UIColor *volIconTint = [YTMULyricInk(1.0, 1.0, self.view) colorWithAlphaComponent:0.5];
            if (volLowIcon) {
                volLowIcon.hidden = NO;
                volLowIcon.frame = CGRectMake(margin, volY + (volH - volIconS) / 2.0, volIconS, volIconS);
                volLowIcon.tintColor = volIconTint;
            }
            if (volHighIcon) {
                volHighIcon.hidden = NO;
                volHighIcon.frame = CGRectMake(W - margin - volIconS, volY + (volH - volIconS) / 2.0, volIconS, volIconS);
                volHighIcon.tintColor = volIconTint;
            }
            CGFloat botY = volY + volH + 12;
            self.mergedLyricButton.hidden = NO;
            self.mergedQueueButton.hidden = NO;
            self.mergedLyricButton.frame = CGRectMake(margin, botY, bottomRowH, bottomRowH);
            self.mergedQueueButton.frame = CGRectMake(W - margin - bottomRowH, botY, bottomRowH, bottomRowH);
            self.mergedSingButton.hidden = NO;
            self.mergedSingButton.frame = CGRectMake((W - bottomRowH) / 2.0, botY, bottomRowH, bottomRowH);
            UILabel *singBadge = [self.mergedSingButton viewWithTag:kYTMUMergedSingBadgeTag];
            if (singBadge)
                singBadge.frame = CGRectMake(0, bottomRowH - 13, bottomRowH, 11);
            for (UIView *sv in self.mergedVolumeView.subviews) {
                if ([sv isKindOfClass:[UISlider class]])
                    YTMUStyleMergedVolumeSlider((UISlider *)sv, self.view);
            }

            mergedTop = coverY + coverS + 16;
            mergedBottom = H - (timesY - 8);
            CGFloat tableH = MAX(0., H - mergedTop - mergedBottom);
            self.tableView.frame = CGRectMake(0, mergedTop, W, tableH);
            // Empty/loading state: the header carrying the status label
            // is hidden on this page, so a no-lyrics song used to settle
            // as a blank blurred cover with no explanation. Surface the
            // status in the lyrics area instead; "Waiting..." (a fetch
            // slot detail) reads as plain loading here, and known
            // title/artist above are never replaced by it.
            {
                static char s_emptyKey;
                UILabel *empty = objc_getAssociatedObject(self, &s_emptyKey);
                if (!empty) {
                    empty = [[UILabel alloc] initWithFrame:CGRectZero];
                    empty.textAlignment = NSTextAlignmentCenter;
                    empty.numberOfLines = 0;
                    empty.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
                    empty.userInteractionEnabled = NO;
                    objc_setAssociatedObject(self, &s_emptyKey, empty, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    [self.view addSubview:empty];
                }
                NSString *status = hdrStatus && [hdrStatus isKindOfClass:UILabel.class]
                    ? ((UILabel *)hdrStatus).text : nil;
                NSString *shown = nil;
                if (self.lyrics.count == 0) {
                    if ([status isEqualToString:@"Waiting..."] || [status isEqualToString:@"Loading..."] ||
                        [status isEqualToString:@"Force Reloading..."])
                        shown = @"Loading...";
                    else if (status.length)
                        shown = [status stringByReplacingOccurrencesOfString:@"[WARN] " withString:@""];
                    else if (self.isLoading)
                        shown = @"Loading...";
                }
                empty.hidden = shown.length == 0;
                empty.text = shown;
                empty.textColor = YTMULyricInk(0.75, 0.75, self.view);
                empty.frame = CGRectMake(margin, mergedTop, trackW, tableH);
                if (!empty.hidden) [self.view bringSubviewToFront:empty];
            }
            // The art panel spans the whole view and accepts touches: it
            // must sit BEHIND the table or every lyric row is unclickable
            // (Build 511 screenshot). The transport lives below the
            // table's frame, so buttons still hit-test through.
            [self.view bringSubviewToFront:self.landscapeArtPanel];
            [self.view bringSubviewToFront:self.tableView];
            [self.view bringSubviewToFront:self.landscapeExitButton];
            if (self.fpsLabel) [self.view bringSubviewToFront:self.fpsLabel];
        } else {
            self.landscapeArtPanel.hidden = YES;
            self.landscapeInfoPanel.hidden = YES;
            if (self.mergedVolumeView) self.mergedVolumeView.hidden = YES;
            if (self.mergedQueueButton) self.mergedQueueButton.hidden = YES;
            if (self.mergedLyricButton) self.mergedLyricButton.hidden = YES;
            if (self.mergedSingButton) self.mergedSingButton.hidden = YES;
            UIView *volLowIconP = [self.landscapeInfoPanel viewWithTag:kYTMUMergedVolumeLowIconTag];
            if (volLowIconP) volLowIconP.hidden = YES;
            UIView *volHighIconP = [self.landscapeInfoPanel viewWithTag:kYTMUMergedVolumeHighIconTag];
            if (volHighIconP) volHighIconP.hidden = YES;
            // Restore the header stream toggles the merged pass hid.
            if (self.tapticStreamButton) self.tapticStreamButton.hidden = NO;
            if (self.singStreamButton) self.singStreamButton.hidden = NO;
            UIView *hdrStatus2 = [self.tableView.tableHeaderView viewWithTag:8888];
            if (hdrStatus2) hdrStatus2.hidden = NO;
            if (self.tableView.tableHeaderView) self.tableView.tableHeaderView.hidden = NO;
            // Restore tableView to full bounds
            self.tableView.frame = self.view.bounds;
        }
        // Back to the wide row: the size fitted for landscape is now too small.
        [self ytmu_refitFontSizeForCurrentWidth];

        CGFloat visibleHeight = H;
        CGFloat bottomPad = mergedPortrait ? MAX(120.0, mergedBottom) : MAX(350.0, visibleHeight * 0.60);

        // The sheet is a half-detent, so its own safe area is usually zero and
        // the top inset has to come from the SCREEN's: without it the first row
        // sits flush against the status bar, and a banner (or the grabber) draws
        // straight over the top line.
        CGFloat screenSafeTop = 0.0;
        if (@available(iOS 11.0, *)) {
            screenSafeTop = self.view.window.safeAreaInsets.top;
        }
        CGFloat topPad = mergedPortrait ? 44.0 : MAX(40.0, screenSafeTop + 24.0);
        UIEdgeInsets current = self.tableView.contentInset;
        if (fabs(current.bottom - bottomPad) > 1.0 || fabs(current.top - topPad) > 1.0) {
            self.tableView.contentInset = UIEdgeInsetsMake(topPad, 0, bottomPad, 0);
            self.tableView.scrollIndicatorInsets = UIEdgeInsetsMake(topPad, 0, bottomPad, 0);
        }
        UIView *existingFooter = self.tableView.tableFooterView;
        if (!existingFooter || fabs(existingFooter.frame.size.height - bottomPad) > 1.0) {
            UIView *footer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, W, bottomPad)];
            footer.backgroundColor = [UIColor clearColor];
            self.tableView.tableFooterView = footer;
        }
    }

    // Header width sync (both orientations)
    UIView *header = self.tableView.tableHeaderView;
    if (header && fabs(header.frame.size.width - self.tableView.bounds.size.width) > 1.0) {
        header.frame = CGRectMake(0, 0, self.tableView.bounds.size.width, 54);
        self.tableView.tableHeaderView = header;
    }

    // The drag bar: a 64x10 capsule centered on the sheet's top edge, above
    // everything else so the blur/animations can never bury it. It sits over
    // the header band, clear of the X (x=16..52) and the menu button
    // (right edge) for any sheet wider than ~160pt.
    UIView *grabber = YTMUGrabberView(self.view);
    if (grabber && grabber.hidden == NO) {
        CGFloat gw = 64.0, gh = 10.0;
        grabber.frame = CGRectMake((W - gw) / 2.0, 9.0, gw, gh);
        [self.view bringSubviewToFront:grabber];
    }
}

// Rotating INTO landscape is the auto-open path's business (the device
// orientation observer), never ours. Rotating back to portrait closes us: the
// landscape fullscreen is a landscape layout, and surviving the rotation left a
// fullscreen PORTRAIT sheet the user never asked for.
//
// This is the INTERFACE orientation hook, which is what makes it safe where
// UIDeviceOrientationDidChangeNotification is not: a face-up jitter in
// landscape never gets here, so it can never close the panel.
- (void)viewWillTransitionToSize:(CGSize)toSize
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:toSize withTransitionCoordinator:coordinator];
    if (toSize.width > toSize.height) return;

    // Both configurations reach this (the embedded instance's view is inside
    // the rotating window), but only an instance that is actually the thing on
    // screen may act. A parked, hidden embedded instance is just sitting in the
    // panel: closing it would restore chrome and collapse a panel the user is
    // happily using.
    if (self.view.hidden || self.view.alpha < 0.05 || !self.view.window) return;
    // Only the fullscreen presentation is "the fullscreen": the tap fallback is
    // a page sheet, which has always followed the rotation and keeps doing so.
    if (self.isModal && self.modalPresentationStyle != UIModalPresentationFullScreen) return;
    // Anything presented above us owns the screen right now. A sibling lyrics
    // instance closes itself (one rotation must not tear the same panel down
    // twice), and a foreign sheet above us -- the settings page, say -- must
    // never have the view under it pulled out from underneath it.
    if (self.presentedViewController) return;
    UIViewController *topMost = topMostViewController();
    if (topMost != self && [topMost isKindOfClass:[YTMULyricsViewController class]]) {
        sendDebugLog(@"[MUSIC] rotate to portrait: another lyrics instance is on top, standing down");
        return;
    }

    // Bump now, not at completion: a chain armed for the landscape orientation
    // that is ending must be dead before anything can present behind the close.
    // The value is re-checked in the completion block, so a decision taken
    // since (a rotate back to landscape) wins over this one.
    NSUInteger generation = YTMUBumpOrientationGeneration();
    void (^close)(void) = ^{
        if (generation != YTMUCurrentOrientationGeneration()) {
            sendDebugLog(@"[MUSIC] rotate to portrait: superseded by a newer orientation decision");
            return;
        }
        // Re-check the INTERFACE: a rotation back to landscape inside the same
        // gesture (or one that started before this close landed) must keep the
        // panel up, not close it and let the stale chain re-present it.
        if (YTMUIsInterfaceLandscape()) {
            sendDebugLog(@"[MUSIC] rotate to portrait: interface is landscape again, keeping the panel");
            return;
        }
        [self ytmu_closeFullscreenWithReason:@"rotated back to portrait"];
    };
    if (coordinator) {
        [coordinator animateAlongsideTransition:nil
                                    completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
            close();
        }];
    } else {
        // No coordinator: fall back to one rotation-animation's worth of delay
        // so we never dismiss mid-rotation.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            close();
        });
    }
}

// The song whose cover this instance is showing or has claimed: the DISPLAY
// intent first, then the loading slot, then the global. Deliberately not
// loadingVideoID alone -- ytmu_selectProvider writes that one back from the id
// it captured at tap time, so a provider tap plus a song skip pointed the art
// path at the previous song.
- (NSString *)ytmu_artworkTargetVideoID {
    NSString *vid = self.artworkVideoID;
    if (!vid.length) vid = self.loadingVideoID;
    if (!vid.length) vid = g_currentVideoID;
    return vid;
}

- (void)ytmu_applyHeaderButtonsForLandscape:(BOOL)landscape {
    // The table header belongs to the portrait sheet. In landscape it is
    // covered by the fullscreen chrome, and its two buttons are hidden so the
    // only close control on screen is landscapeExitButton.
    UIButton *headerClose = YTMUHeaderCloseButton(self.tableView.tableHeaderView);
    if (headerClose) headerClose.hidden = landscape;
    if (self.headerMenuButton) self.headerMenuButton.hidden = landscape;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.displayLink invalidate];
    [self.providerPollTimer invalidate];
    [self ytmu_cancelTranslateStream];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Appearing IS a new open, so the rotate/pref close latch is dropped here:
    // it guards the close, not the lifetime of the instance (the embedded one
    // outlives every close and is reused by the panel).
    YTMUSetClosedByRotation(self, NO);
    [self ytmu_assertOnTop];
    NSString *vid = YTMUResolveCurrentVideoID();
    if (vid) {
        [self ytmu_requestSongMetaForVideo:vid];
        [self ytmu_loadProviderMetaForVideo:vid];
    }
    [self ytmu_updateLandscapeMetadata];
    if (vid && (![vid isEqualToString:self.loadingVideoID] || (self.lyrics.count == 0 && !self.isLoading))) {
        [self fetchLyricsForVideo:vid];
    }
}

- (void)handleLyricsDidLoad:(NSNotification *)notif {
    // A closed instance stays closed. This notification is process-wide and
    // filtered only by video id, so a fetch belonging to a sibling instance
    // (the modal and the embedded panel are both alive during a rotation) used
    // to re-show a panel the user had just dismissed.
    if (YTMUIsClosedByRotation(self)) return;
    NSString *videoID = notif.object;
    NSArray *lyrics = notif.userInfo[@"lyrics"];
    if (videoID && lyrics && [videoID isEqualToString:g_currentVideoID]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            UILabel *statusLabel = [self.tableView.tableHeaderView viewWithTag:8888];
            if (statusLabel) statusLabel.text = @"";
            [self updateLyrics:lyrics];
            // A retranslate is over as soon as a payload lands (the watchdog
            // covers the case where the server answered from cache and the
            // notification never fires).
            if (s_retranslateRunning) [self ytmu_endRetranslate:YES];
        });
    }
}

- (void)handleSongChange:(NSNotification *)notif {
    NSString *videoID = notif.object;
    if (videoID) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self ytmu_stopProviderPoll];
            [self ytmu_setProbing:NO];
            [self ytmu_cancelTranslateStream];
            [self ytmu_typeResetAll];
            // Disarm the reveal: a new song's translation is a cached payload
            // until a live fetch proves otherwise, and a leftover YES from the
            // previous song would animate this one for no reason.
            self.typewriterLive = NO;
            // One gate for everything a new song must forget, keyed on the song
            // that actually changed -- the DISPLAY ids, not loadingVideoID.
            // That field is rewritten by other writers (ytmu_selectProvider
            // writes back the id it captured at tap time), so a conditional
            // built on it could be skipped and the previous song's cover,
            // brightness bucket and ink tint all survived the change; the
            // pointer compare in viewDidLayoutSubviews then made the stale art
            // permanent.
            BOOL songChanged = (![self.displayedVideoID isEqualToString:videoID] ||
                                ![self.artworkVideoID isEqualToString:videoID]);
            if (songChanged) {
                self.currentIndex = -1;
                UILabel *statusLabel = [self.tableView.tableHeaderView viewWithTag:8888];
                statusLabel.text = @"";
                self.lyrics = @[];
    // A cleared payload must not leave the previous song's windows in the
    // table the tick scans.
    [self ytmu_rebuildTimingTable];
                [self.tableView reloadData];
                // Art + background state, unconditional inside the change: the
                // new song claims the display intent first, then the old cover
                // is dropped from both image views.
                self.artworkVideoID = videoID;
                self.artworkImageView.image = nil;
                self.landscapeArtImageView.image = nil;
                g_ytmu_bgLight = -1;
                s_ytmuArtworkMean = nil;
                // Back to unsampled ink until the new cover lands, instead of
                // showing the previous song's tint on the chrome and lyrics.
                [self ytmu_refreshBgDerivedInk];
                // New song: drop stale per-song state so the retry chains
                // refill it (stale title/artist otherwise stick forever,
                // and the switcher would point at the old video's index).
                // The extrapolated media clock must restart too, or the new
                // song opens at the old song's position.
                self.clockRawTime = 0;
                self.clockRawWall = 0;
                self.activeIndexes = nil;
                self.lastColorKey = nil;
                self.ytmuLastSungRow = -1;
                YTMUResetScrollTracking();
                self.cachedWordLayoutKey = nil;
                self.cachedWordRects = nil;
                self.isLoading = NO;
                self.loadingSince = nil;
                self.landscapeTitleLabel.text = @"";
                self.landscapeArtistLabel.text = @"";
                self.lastSongTitle = nil;
                self.lastSongArtist = nil;
                self.songMetaVideoID = nil;
                self.lastProvider = nil;
                self.providerCandidates = nil;
                self.providerIndex = -1;
                [self ytmu_refreshProviderSwitcher];
            }
            // Cover and header text first, in parallel with everything below --
            // never after the lyrics response, the JWT or a server round trip.
            // The URL is the same one the server hands out from
            // GET /api/lyrics/image (i.ytimg.com/vi/<id>/maxresdefault.jpg with
            // the hqdefault fallback), so this costs no extra request and does
            // not need the stream's meta event to carry art.
            [self ytmu_requestArtworkOnce:videoID];
            [self ytmu_updateLandscapeMetadata];
            // Metadata + provider list come from the server for the new song:
            // two tiny reads, no provider traffic. They land whether the
            // lyrics come from the network, the server cache or the device
            // file cache. The lyrics of every provider then move into device
            // RAM so the source switcher is instant.
            [self ytmu_requestSongMetaForVideo:videoID];
            [self ytmu_loadProviderMetaForVideo:videoID];
            [self ytmu_loadProviderLyricsForVideo:videoID];
            [self fetchLyricsForVideo:videoID];
        });
    }
}

- (void)ytmu_volumeChanged:(NSNotification *)notif {
    if (!YTMULyricsPreference(@"lyricsFpsMeter", YES)) return;
    id param = notif.userInfo[@"AVSystemController_AudioVolumeNotificationParameter"];
    float vol = -1;
    if ([param isKindOfClass:[NSNumber class]]) {
        vol = [param floatValue];
    } else if ([param isKindOfClass:[NSDictionary class]]) {
        id v = ((NSDictionary *)param)[@"Volume"];
        if ([v isKindOfClass:[NSNumber class]]) vol = [v floatValue];
    }
    if (vol < 0) return;
    float prev = self.lastVolume;
    self.lastVolume = vol;
    if (prev >= 0 && vol < prev - 0.001) {
        self.fpsLabel.hidden = !self.fpsLabel.hidden;
        if (!self.fpsLabel.hidden) {
            self.fpsTicks = 0;
            self.fpsWindowStart = CACurrentMediaTime();
            self.fpsLabel.text = @"... fps";
        }
        sendDebugLog(@"[FPS] readout toggled by volume-down");
    }
}

// Sample new artwork; when the background flips bright/dark, re-resolve
// every background-derived color so text keeps contrasting with the blur
// instead of following the OS theme.
- (void)ytmu_probeArtworkBrightness:(UIImage *)img {
    if (YTMUProbeArtworkBrightness(img)) [self ytmu_refreshBgDerivedInk];
}

// The thick drag bar is the affordance the reader grabs, so its pan is ours
// and forwards onto the sheet. iOS exposes no API for a custom view to drive
// a UISheetPresentationController continuously (the system grabber owns that,
// and prefersGrabberVisible stays off or the sheet wears two bars), so the
// bar drag is a FINITE gesture: pull down past the threshold dismisses, push
// up past it jumps onto the large detent. Velocity counts, so a quick flick
// works without the full travel; under the threshold the touch is a dead drag
// and pops back (same feel as a rubber-banded detent snap).
- (void)ytmu_grabberPan:(UIPanGestureRecognizer *)gr {
    // A threshold-only pan reads as broken: the user grabs the bar, drags, and
    // nothing moves until the release happens to cross a line. The sheet API
    // has no continuous drive, so the DRAG ITSELF is ours: follow the finger
    // with resistance on self.view.transform, then on release decide
    // dismiss / large / snap-back from where the finger actually ended up.
    CGPoint tr = [gr translationInView:self.view];
    CGPoint vel = [gr velocityInView:self.view];
    switch (gr.state) {
        case UIGestureRecognizerStateBegan: {
            sendDebugLog(@"[MUSIC] lyrics grabber pan began (live drag feedback)");
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            self.view.transform = CGAffineTransformIdentity;
            [CATransaction commit];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            BOOL atLarge = NO;
            if (@available(iOS 15.0, *)) {
                UISheetPresentationController *sheet = self.sheetPresentationController;
                atLarge = sheet && [sheet.selectedDetentIdentifier isEqualToString:UISheetPresentationControllerDetentIdentifierLarge];
            }
            CGFloat h = self.view.bounds.size.height;
            CGFloat ty;
            if (tr.y >= 0.0) {
                // Downwards: follow at ~0.6 resistance so the sheet visibly
                // yields while the finger is down.
                ty = MIN(tr.y * 0.6, h * 0.55);
            } else {
                // Upwards: stretch toward large at ~0.35 resistance; there is
                // no detent taller than large, so from large only rubber-band.
                ty = MAX(tr.y * (atLarge ? 0.12 : 0.35), -h * 0.18);
            }
            // A transform write outside a disabled transaction takes a 0.25s
            // implicit animation and the drag trails the finger.
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            self.view.transform = CGAffineTransformMakeTranslation(0, ty);
            [CATransaction commit];
            break;
        }
        case UIGestureRecognizerStateEnded: {
            // Reset FIRST: whether we dismiss, grow or snap back, the sheet
            // must end the gesture at its own geometry and let the chosen
            // animation run from there, never from a stale offset.
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            self.view.transform = CGAffineTransformIdentity;
            [CATransaction commit];
            if (tr.y > 120.0 || vel.y > 800.0) {
                sendDebugLog(@"[MUSIC] lyrics grabber pan -> dismiss");
                [self dismissViewControllerAnimated:YES completion:nil];
                break;
            }
            if (tr.y < -100.0 || vel.y < -800.0) {
                if (@available(iOS 15.0, *)) {
                    UISheetPresentationController *sheet = self.sheetPresentationController;
                    if (sheet && ![sheet.selectedDetentIdentifier isEqualToString:UISheetPresentationControllerDetentIdentifierLarge]) {
                        sendDebugLog(@"[MUSIC] lyrics grabber pan -> large detent");
                        [sheet animateChanges:^{
                            sheet.selectedDetentIdentifier = UISheetPresentationControllerDetentIdentifierLarge;
                        }];
                    }
                }
            }
            break;
        }
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed:
        default: {
            // A transitional state carries no commitment: bounce back.
            [UIView animateWithDuration:0.3
                delay:0.0
                options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                animations:^{ self.view.transform = CGAffineTransformIdentity; }
                completion:nil];
            break;
        }
    }
}

- (void)ytmu_applySeekColors {
    YTMUApplySeekColors(self.landscapeProgressTrack, self.landscapeProgressFill,
                        self.landscapeProgressKnob, self.landscapeElapsedLabel,
                        self.landscapeTotalLabel, self.view);
}

- (void)ytmu_refreshChromeInk {
    // Buttons, pills, and transport chrome follow the blurred-artwork
    // brightness (not the OS theme) so they stay readable on any cover.
    // Re-run whenever the bg bucket changes; snapshots are static colors.
    UIView *ref = self.view;
    UIColor *ink = YTMULyricInk(0.9, 0.9, ref);
    UIColor *fill = YTMULyricFill(ref);
    void (^tintBtn)(UIButton *) = ^(UIButton *b) {
        if (!b) return;
        b.tintColor = ink;
        [b setTitleColor:ink forState:UIControlStateNormal];
    };
    if (self.headerMenuButton) {
        tintBtn(self.headerMenuButton);
        self.headerMenuButton.backgroundColor = fill;
    }
    if (self.tapticStreamButton) self.tapticStreamButton.backgroundColor = fill;
    if (self.singStreamButton) self.singStreamButton.backgroundColor = fill;
    if (self.landscapeTapticButton) self.landscapeTapticButton.backgroundColor = fill;
    if (self.landscapeSingButton) self.landscapeSingButton.backgroundColor = fill;
    [self ytmu_refreshStreamButtons];
    if (self.landscapeArtImageView) self.landscapeArtImageView.backgroundColor = fill;
    [self ytmu_applySeekColors];
    tintBtn(self.landscapePrevButton);
    tintBtn(self.landscapeNextButton);
    tintBtn(self.landscapeReloadButton);
    tintBtn(YTMURetranslateButton(self.landscapeToolbar));
    tintBtn(self.landscapeProviderButton);
    tintBtn(self.providerPrevButton);
    tintBtn(self.providerNextButton);
    tintBtn(self.landscapeExitButton);
    if (self.landscapeToolbar) self.landscapeToolbar.backgroundColor = fill;
    if (self.landscapeExitButton) self.landscapeExitButton.backgroundColor = fill;
    if (self.providerSwitcherLabel) self.providerSwitcherLabel.textColor = YTMULyricInk(0.75, 0.75, ref);
    UILabel *statusLabel = [self.tableView.tableHeaderView viewWithTag:8888];
    if (statusLabel) statusLabel.textColor = YTMULyricInk(0.7, 0.75, ref);
    UIView *grabber = YTMUGrabberView(ref);
    if (grabber) grabber.backgroundColor = fill;
    if (self.fpsLabel) self.fpsLabel.textColor = YTMULyricInk(0.7, 0.75, ref);
    [self ytmu_setLandscapePlaying:self.landscapeIsPlaying];
}

- (void)ytmu_refreshBgDerivedInk {
    self.view.backgroundColor = YTMUBgBaseColor(self.view);
    if (self.darkOverlay) self.darkOverlay.backgroundColor = YTMUBgOverlayColor(self.view);
    [self ytmu_applyLandscapeTheme];
    if (self.landscapeTitleLabel) self.landscapeTitleLabel.textColor = YTMULyricInk(1.0, 1.0, self.view);
    if (self.landscapeArtistLabel) self.landscapeArtistLabel.textColor = YTMULyricInk(0.6, 0.6, self.view);
    // Elapsed/total colours are ytmu_applySeekColors' (via the chrome
    // refresh below), so they follow the song with the fill and knob.
    [self ytmu_refreshChromeInk];
    // reloadData keeps the scroll offset; cells re-resolve ink in configureCell.
    if (self.tableView) [self.tableView reloadData];
}

- (void)ytmu_applyArtworkImage:(UIImage *)img forVideoID:(NSString *)videoID {
    if (!img || !videoID.length) return;
    // Guarded on the DISPLAY INTENT (artworkVideoID, then the live player id),
    // never on loadingVideoID: that one is written by the two cache branches,
    // the network branch, forceReloadLyrics and ytmu_selectProvider -- which
    // writes back the id it captured at tap time, so a provider tap followed by
    // a song skip rolled it back to the previous video. A late response for the
    // old song was therefore accepted, painted the OLD cover into both image
    // views and stamped artworkVideoID, which made the pointer compare in
    // viewDidLayoutSubviews a permanent no-op.
    if (![videoID isEqualToString:self.artworkVideoID]) {
        NSString *cur = YTMUResolveCurrentVideoID();
        if (cur.length && [videoID isEqualToString:cur]) {
            // The song on screen that this instance had not claimed yet (the
            // view was built after the fetch started): adopt it, never drop a
            // current song's cover.
            self.artworkVideoID = videoID;
        } else {
            sendDebugLog([NSString stringWithFormat:@"[MUSIC] artwork dropped for %@ (display %@ / current %@)",
                          videoID, self.artworkVideoID ?: @"(nil)", cur ?: @"(nil)"]);
            return;
        }
    }
    // The fullscreen card is written first and directly: it must not depend on
    // artworkImageView (or on the layout pointer compare) to show the new
    // song's cover.
    YTMUSetThumbnailImage(self.landscapeArtImageView, img);
    [UIView transitionWithView:self.artworkImageView duration:0.4 options:UIViewAnimationOptionTransitionCrossDissolve animations:^{
        self.artworkImageView.image = img;
    } completion:nil];
    self.artworkVideoID = videoID;
    [self ytmu_probeArtworkBrightness:img];
    [self ytmu_applySongTint:img];
}

// Ask for a song's cover at most once per instance, so the several paths that
// want artwork (song change, the fetch branches, the updateLyrics: safety net)
// cannot pile up duplicate image requests for the same song.
- (void)ytmu_requestArtworkOnce:(NSString *)videoID {
    if (!videoID.length) return;
    NSString *asked = objc_getAssociatedObject(self, &s_ytmuArtRequestKey);
    if (asked.length && [asked isEqualToString:videoID]) return;
    objc_setAssociatedObject(self, &s_ytmuArtRequestKey, [videoID copy], OBJC_ASSOCIATION_COPY_NONATOMIC);
    [self loadArtworkForVideo:videoID];
}

- (void)ytmu_applySongTint:(UIImage *)img {
    self.songTintView = YTMUApplySongTint(img, self.view, self.blurView, self.songTintView);
}

- (void)loadArtworkForVideo:(NSString *)videoID {
    __weak typeof(self) weakSelf = self;
    YTMULoadArtworkForVideo(videoID, ^(UIImage *img, NSString *vid) {
        [weakSelf ytmu_applyArtworkImage:img forVideoID:vid];
    });
}

// The ONLY way a full fetch is started. Turnstile is never a gate here.
//
// The server falls back to its own shared JWT pool whenever a request carries
// no `jwt` param (server/pipeline.py does `if not jwt_token: jwt_token =
// pick_jwt()`), and that pool is kept warm by every device that contributes a
// token on any /api/lyrics request. So a missing token costs us NOTHING: the
// request just goes out immediately and the server picks one. Waiting for a
// local challenge instead meant a cold start sat idle for up to 10s on the
// very request that is also the SSE translation stream (see
// YTMULyricsStreamTranslateEnabled in fetchFullLyricsForVideo: below), which
// is the whole point of that fetch.
//
// Route taken:
//   cached token  a token is already on the manager, so it rides along for free
//   pool          none cached, so the request goes out with none and the server
//                 pool answers it; the challenge is kicked off in the
//                 background purely to keep the manager warm for later requests
//                 and to contribute a token to that pool on the next call.
//                 Fire-and-forget: the completion is nil, so a token that
//                 arrives later never triggers a second fetch.
- (void)ytmu_startFullFetchForVideoID:(NSString *)videoID force:(BOOL)force from:(NSString *)from {
    NSString *cached = [YTMUTurnstileManager sharedManager].jwtToken;
    BOOL haveCached = (cached.length > 0);
    sendDebugLog([NSString stringWithFormat:@"[MUSIC] full fetch without waiting for Turnstile (%@, %@)",
                  haveCached ? @"cached token" : @"pool", from ?: @"fetch"]);
    [self fetchFullLyricsForVideo:videoID jwt:(haveCached ? cached : nil) force:force];
    if (haveCached) return;
    [[YTMUTurnstileManager sharedManager] getJWTTokenWithCompletion:nil];
}

- (void)fetchFullLyricsForVideo:(NSString *)videoID jwt:(NSString *)jwt force:(BOOL)force {
    if (![self.loadingVideoID isEqualToString:videoID]) {
        self.isLoading = NO;
        self.loadingSince = nil;
        if ([g_globalLoadingVideoID isEqualToString:videoID]) {
            YTMUReleaseGlobalFetch();
        }
        return;
    }

    // ONE endpoint carries the lyrics now, and it is an SSE one.
    //
    // This used to be two requests for the same song in sequence: a blocking
    // `?fast=1` that hoped to paint something quickly, and then this. `fast=1`
    // existed because the old pipeline had no way to say "give me whatever you
    // have first" -- so the phone asked for a deliberately lesser thing and then
    // asked again for the real one. The race route can do that natively: it
    // pushes `lyrics` every time a provider beats the current best score, so
    // line-synced lands before word-synced and both land before the translation
    // finishes. Measured on Lixpftlm0Eo: raw/Unison (55 lines, 0 wbw) -> raw/AMLL
    // (58 lines, 58 wbw) -> final, three pushes, none of them waiting on the
    // others.
    //
    // So the ladder is not a fast tier plus a full tier, it is one stream that
    // improves while you watch. `fast=1` on this path is gone; the blocking
    // `/api/lyrics` below survives ONLY as the stream-died fallback, reached
    // through ytmu_streamFallbackForVideoID (which latches tstreamFallbackUsed
    // first, so this branch cannot recurse back into the stream).
    if (!self.tstreamFallbackUsed) {
        [self ytmu_openTranslateStream:videoID jwt:jwt force:force];
        return;
    }

    NSString *fullURL = [NSString stringWithFormat:@"%@/api/lyrics?v=%@&lang=%@%@", YTMUApiBase(), videoID, YTMUUrlEncode(YTMUTargetLang()), YTMUAutoZhParam()];
    if (force) {
        fullURL = [fullURL stringByAppendingString:@"&force=1"];
    }
    if (jwt) {
        fullURL = [fullURL stringByAppendingFormat:@"&jwt=%@", jwt];
    }

    [[[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:fullURL] completionHandler:^(NSData *fullData, NSURLResponse *fullRes, NSError *fullErr) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.isLoading = NO;
            self.loadingSince = nil;
            if ([g_globalLoadingVideoID isEqualToString:videoID]) {
                YTMUReleaseGlobalFetch();
            }

            if (![self.loadingVideoID isEqualToString:videoID]) return;

            UILabel *statusLabel = [self.tableView.tableHeaderView viewWithTag:8888];
            if (fullData && !fullErr) {
                NSDictionary *fullDict = [NSJSONSerialization JSONObjectWithData:fullData options:0 error:nil];
                if (YTMULyricsIsUsable(fullDict[@"lyrics"], fullDict)) {
                    statusLabel.text = @"";
                    // Same rule as the fast request: only a live pipeline may
                    // animate. This branch is the stream-off / stream-dead
                    // path, where the translation lands in one piece, so the
                    // reveal is off unless the server ran one just now.
                    id cf = fullDict[@"cached"];
                    self.typewriterLive = (cf != nil) && ![cf boolValue];
                    if (!g_lyricsCache) g_lyricsCache = [[NSMutableDictionary alloc] init];
                    g_lyricsCache[videoID] = fullDict[@"lyrics"];
                    YTMULyricsCacheSave(videoID, fullDict[@"lyrics"]);
                    id fs = fullDict[@"song"], fa = fullDict[@"artist"], fp = fullDict[@"source"];
                    if ([fs isKindOfClass:[NSString class]] && ((NSString *)fs).length) self.lastSongTitle = fs;
                    if ([fa isKindOfClass:[NSString class]] && ((NSString *)fa).length) self.lastSongArtist = fa;
                    if ([fp isKindOfClass:[NSString class]] && ((NSString *)fp).length) self.lastProvider = fp;
                    [self ytmu_applyProviderMeta:fullDict forVideoID:videoID];
                    [self ytmu_updateLandscapeMetadata];
                    [self updateLyrics:fullDict[@"lyrics"]];
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"YTMULyricsDidLoad"
                                                                        object:videoID
                                                                      userInfo:@{@"lyrics": fullDict[@"lyrics"]}];
                } else if (self.lyrics.count == 0) {
                    statusLabel.text = @"[WARN] 找不到歌詞 / No lyrics found";
                    if (self.isModal) self.view.hidden = NO;
                    self.lyrics = @[];
    // A cleared payload must not leave the previous song's windows in the
    // table the tick scans.
    [self ytmu_rebuildTimingTable];
                    [self.tableView reloadData];
                }
            } else if (self.lyrics.count == 0) {
                statusLabel.text = @"[WARN] 網路錯誤 / Network error";
                if (self.isModal) self.view.hidden = NO;
                self.lyrics = @[];
    // A cleared payload must not leave the previous song's windows in the
    // table the tick scans.
    [self ytmu_rebuildTimingTable];
                [self.tableView reloadData];
            }
        });
    }] resume];
}

- (void)ytmuCheckServerUpgradeForVideoID:(NSString *)videoID {
    if (!videoID.length) return;
    if (!YTMULyricsPreference(@"lyricsAutoUpdate", YES)) return;
    NSArray *tierLyrics = g_lyricsCache[videoID] ?: YTMULyricsCacheLoad(videoID);
    if (!tierLyrics) return;
    static NSMutableDictionary *g_upgradeLastCheck = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        g_upgradeLastCheck = [NSMutableDictionary dictionary];
    });
    NSDate *last = g_upgradeLastCheck[videoID];
    if (last && [[NSDate date] timeIntervalSinceDate:last] < 300) return;
    g_upgradeLastCheck[videoID] = [NSDate date];

    // Same question, same endpoint: /api/lyrics/stream?probe=1 answers "do you
    // hold something better?" with one disk read and NO provider traffic, then
    // closes. That is what /api/lyrics/check was, and it is a mode rather than
    // a route now so the tier vocabulary lives in one place.
    //
    // The request itself is issued by -ytmu_probeServerTierForVideoID: in
    // LyricsStream.x, not here. YTMULyricsSSEClient is defined there and Logos
    // does not share classes across translation units, so the type is simply
    // undeclared in this file.
    [self ytmu_probeServerTierForVideoID:videoID];
}

- (void)fetchLyricsForVideo:(NSString *)videoID {
    if (!videoID || videoID.length == 0) return;

    // Being asked for lyrics again is an open, so the close latch goes: the
    // re-open path (settings toggle, the panel coming back, a song change)
    // lands here and must be able to paint again.
    YTMUSetClosedByRotation(self, NO);

    if (!g_lyricsCache) {
        g_lyricsCache = [[NSMutableDictionary alloc] init];
    }

    // Display intent, claimed before any branch (including the two early
    // "Waiting..." returns below): every art/metadata response is validated
    // against this id, so a late answer for the previous song is dropped and
    // the song on screen is never dropped.
    self.artworkVideoID = videoID;

    // Metadata + provider list first, so the full screen header and the
    // switcher are right even when the lyrics turn out to be a cache hit.
    [self ytmu_requestSongMetaForVideo:videoID];
    [self ytmu_loadProviderMetaForVideo:videoID];
    [self ytmu_loadProviderLyricsForVideo:videoID];

    if (g_lyricsCache[videoID]) {
        UILabel *statusLabel = [self.tableView.tableHeaderView viewWithTag:8888];
        statusLabel.text = @"";
        self.loadingVideoID = videoID;
        self.isLoading = NO;
        // RAM cache hit: the translation already exists, so it paints whole.
        self.typewriterLive = NO;
        [self ytmu_requestArtworkOnce:videoID];
        [self updateLyrics:g_lyricsCache[videoID]];
        [self ytmuCheckServerUpgradeForVideoID:videoID];
        return;
    }
    if (YTMULyricsCacheEnabled()) {
        NSArray *fileCached = YTMULyricsCacheLoad(videoID);
        if (fileCached) {
            if (!g_lyricsCache) g_lyricsCache = [[NSMutableDictionary alloc] init];
            g_lyricsCache[videoID] = fileCached;
            UILabel *statusLabel = [self.tableView.tableHeaderView viewWithTag:8888];
            statusLabel.text = @"";
            self.loadingVideoID = videoID;
            self.isLoading = NO;
            self.typewriterLive = NO;  // on-device cache hit, same reasoning
            [self ytmu_requestArtworkOnce:videoID];
            [self updateLyrics:fileCached];
            [self ytmuCheckServerUpgradeForVideoID:videoID];
            return;
        }
    }

    UILabel *statusLabel = [self.tableView.tableHeaderView viewWithTag:8888];
    statusLabel.text = @"Loading...";

    if (![videoID isEqualToString:self.loadingVideoID]) {
        self.currentIndex = -1;
        self.activeIndexes = nil;
        self.lyrics = @[];
    // A cleared payload must not leave the previous song's windows in the
    // table the tick scans.
    [self ytmu_rebuildTimingTable];
        [self.tableView reloadData];
        if (self.isModal) self.view.hidden = NO;
    }

    if (g_globalLoadingInFlight && [g_globalLoadingVideoID isEqualToString:videoID]) {
        if (g_loadingSince && [[NSDate date] timeIntervalSinceDate:g_loadingSince] > 45) {
            sendDebugLog(@"[WARN] Reclaiming stale global fetch slot");
            YTMUReleaseGlobalFetch();
        } else {
            statusLabel.text = @"Waiting...";
            return;
        }
    }
    if (self.isLoading && [self.loadingVideoID isEqualToString:videoID]) {
        if (self.loadingSince && [[NSDate date] timeIntervalSinceDate:self.loadingSince] <= 45) {
            statusLabel.text = @"Waiting...";
            return;
        }
        sendDebugLog(@"[WARN] Reclaiming stale instance fetch slot");
    }

    g_globalLoadingInFlight = YES;
    g_globalLoadingVideoID = videoID;
    g_loadingSince = [NSDate date];
    self.isLoading = YES;
    self.loadingVideoID = videoID;
    self.loadingSince = [NSDate date];

    [self ytmu_requestArtworkOnce:videoID];

    // No `?fast=1` probe here any more.
    //
    // It was here to buy a fast first paint, and it bought two round-trips for one
    // song: the probe went out, came back with whatever the deliberately reduced
    // pipeline had (often nothing, since the fast key is only written by the fast
    // pipeline and the phone is the only thing that asks for it), and then the
    // real fetch went out anyway. Worst case the panel waited on BOTH. Best case
    // it painted twice and threw the first paint away.
    //
    // The SSE route pushes every provider improvement as it lands, so the first
    // paint is the first line of the ladder rather than the end of a smaller one.
    // Same call ytmu_startFullFetchForVideoID makes for every other trigger; the
    // slot bookkeeping above (global + instance loading) is unchanged and is
    // released by whichever branch ends up finishing.
    [self ytmu_startFullFetchForVideoID:videoID force:NO from:@"open"];
}

- (void)ytmu_assertOnTop {
    // Embed only (tag 9999): YT reorders/unhides its engagement-panel
    // content at any time (song change, layout passes), which buries the
    // lyrics view again after updateLyrics put it on top. Modal sheets are
    // presented above YT by UIKit and need nothing here.
    if (self.isModal) return;
    if (self.view.tag != 9999) return;
    UIView *contentContainer = self.view.superview;
    if (!contentContainer) return;
    if ([contentContainer.subviews lastObject] != self.view) {
        [contentContainer bringSubviewToFront:self.view];
    }
    // Never blank the panel: only hide YT siblings while our view is
    // actually visible AND showing lyrics (lyricsAlwaysOn off + hidden or
    // empty sheet = native panel).
    if (self.view.hidden || self.view.alpha < 0.05 || !self.view.window) return;
    if (self.lyrics.count == 0) return;
    for (UIView *sub in contentContainer.subviews) {
        if (sub != self.view && sub.tag != 9999 && !sub.hidden) sub.hidden = YES;
    }
    // The panel's own header (with its dismiss control) lives one level up, so
    // the loop above never reached it and its X stayed visible next to our
    // fullscreen exit button -- the third close control. Hidden with the same
    // rule, restored by ytmu_restoreHostingPanelChrome.
    UIView *panelHeader = YTMUPanelHeaderSibling(contentContainer);
    if (panelHeader && !panelHeader.hidden) panelHeader.hidden = YES;
}

- (BOOL)ytmu_lyricHasTiming:(NSDictionary *)lyric {
    return YTMULyricHasTiming(lyric);
}

- (double)ytmu_startMsForLyric:(NSDictionary *)lyric {
    return YTMULyricStartMs(lyric);
}

- (BOOL)ytmu_lyricAtIndexHasTiming:(NSInteger)index {
    return YTMULyricAtIndexHasTiming(self.lyrics, index);
}

- (double)ytmu_endMsForLyricAtIndex:(NSInteger)index {
    return YTMULyricEndMsAtIndex(self.lyrics, index);
}

- (NSIndexSet *)ytmu_activeIndexesAtMs:(double)nowMs {
    return YTMUActiveIndexesAtMs(self.timingTable, self.timingCount,
                                 (NSInteger)self.lyrics.count, nowMs);
}

// The per-line [start, end) table the tick scans. Rebuilt when the payload
// changes and never otherwise: an end time comes from the line's own duration OR
// from walking its parts for the last word, and a part's timing is immutable
// once parsed. end <= start marks a line that can never be active.
- (void)ytmu_rebuildTimingTable {
    NSUInteger count = 0;
    self.timingTable = YTMUBuildTimingTable(self.lyrics, &count);
    self.timingCount = count;
}

// Single entry point for every programmatic lyric scroll (line advance,
// tap-to-seek). `instant` forces the jump the far-jump rule asks for; a
// target arriving while an animated scroll is still in flight retargets
// from the presented position instead of jumping (see below).
//
// The resting position is braccato's: the sung line sits at 37% of the VISIBLE
// height rather than dead centre, which leaves the lines still to come room
// below it. That needs a computed offset, not -scrollToRowAtIndexPath:, because
// the table has a header and the table's own `Middle` ignores it.
- (void)ytmu_scrollToRow:(NSInteger)row instant:(BOOL)instant {
    YTMUScrollTableToRow(self.tableView, (NSInteger)self.lyrics.count, row, instant);
}

- (void)updatePlaybackTime {
    self.fpsTicks++;
    NSTimeInterval fpsNow = CACurrentMediaTime();
    self.fpsLastTickAt = fpsNow;
    // Start of the body, for the cost measurement that is stamped at the end.
    self.fpsBodyStart = fpsNow;
    // The frame GAP, reported next to the body cost because the two answer
    // different questions and only together do they say anything:
    //   gap   -- how long the link waited between callbacks. At a steady 60Hz
    //            this is 16.66ms, and it is the reason the rate is 60.
    //   body  -- how long THIS callback actually took (stamped at the end).
    // A rate on its own cannot tell "the main thread is busy" from "the link is
    // being throttled", and my first attempt at this metric got it exactly
    // backwards: it timed the gap and called it the cost, so it printed
    // `tick=16.66ms` on a 60fps reading and could not have distinguished a slow
    // tick from a fast one.
    NSTimeInterval gapMs = (fpsNow - self.fpsGapLastAt) * 1000.0;
    self.fpsGapLastAt = fpsNow;
    if (fpsNow - self.fpsWindowStart >= 1.0) {
        NSInteger fps = (NSInteger)(self.fpsTicks / MAX(fpsNow - self.fpsWindowStart, 0.001));
        NSInteger maxFps = (NSInteger)[UIScreen mainScreen].maximumFramesPerSecond;
        double meanMs = (self.fpsTickSamples > 0) ? (self.fpsTickMsTotal / self.fpsTickSamples) : 0.0;
        NSString *cost = [NSString stringWithFormat:@" body=%.2fms peak=%.2fms gap=%.2fms",
                          meanMs, self.fpsTickMsMax, gapMs];
        self.fpsTicks = 0;
        self.fpsWindowStart = fpsNow;
        self.fpsTickMsTotal = 0.0;
        self.fpsTickMsMax = 0.0;
        self.fpsTickSamples = 0;
        if (self.fpsLabel && !self.fpsLabel.hidden) {
            self.fpsLabel.text = [NSString stringWithFormat:@"%ld/%ld fps", (long)fps, (long)maxFps];
        }
        sendDebugLog([NSString stringWithFormat:@"[FPS] lyric render rate %ld fps (panel max %ld)%@",
                      (long)fps, (long)maxFps, cost]);
    }
    // Self-healing z-order (~1/sec at the 120fps tick): YT reshuffles panel
    // subviews behind our back; the check itself is a pointer compare so
    // per-frame cost is ~zero. No-op for modal sheets (see ytmu_assertOnTop).
    static int ytmuTopAssertTick = 0;
    if ((++ytmuTopAssertTick % 120) == 0) {
        [self ytmu_assertOnTop];
    }
    // Backstop for the auto-open switch (the settings notification is the fast
    // path): same ~1/s rate, one NSUserDefaults dictionary read.
    static int ytmuAutoOpenTick = 0;
    if ((++ytmuAutoOpenTick % 120) == 0) {
        [self ytmu_enforceFullscreenAutoOpen];
    }
    if (self.landscapeInfoPanel && !self.landscapeInfoPanel.hidden) {
        [self ytmu_updateLandscapeProgress];
        // playerResponse can arrive after the panel opens; keep retrying
        // until a real title/artist is shown (throttled: ~1/sec at 120fps).
        static int landscapeMetaRetryTick = 0;
        BOOL needTitle = (self.landscapeTitleLabel.text.length == 0 ||
                          [self.landscapeTitleLabel.text isEqualToString:@"Now Playing"]);
        if ((needTitle || self.landscapeArtistLabel.text.length == 0) &&
            (landscapeMetaRetryTick++ % 120) == 0) {
            [self ytmu_updateLandscapeMetadata];
        }
    }
    if (!self.isSynced || self.lyrics.count == 0) {
        // Nothing to reveal without timing: drop any mask and state the tick
        // would otherwise never get to clean up (it returns here too).
        if (self.typeState.count) [self ytmu_typeResetAll];
        return;
    }

    double currentTime = 0;
    NSTimeInterval tickNow = CACurrentMediaTime();
    double rawTime = 0;
    if (g_activePlayer) {
        if ([g_activePlayer respondsToSelector:@selector(currentVideoMediaTime)]) {
            rawTime = [g_activePlayer currentVideoMediaTime];
        } else if ([g_activePlayer respondsToSelector:@selector(currentMediaTime)]) {
            rawTime = [g_activePlayer currentMediaTime];
        }
    }
    if (rawTime > 0) {
        // Extrapolated media clock (braccato tickView parity): the player
        // clock updates discretely, so rebasing on every sample and
        // extrapolating locally keeps the wipe smooth between samples.
        // A clock that stops advancing (paused/stall) freezes after 0.2s
        // instead of running ahead; seeks rebase via the sample jump.
        if (fabs(rawTime - self.clockRawTime) > 0.0005) {
            self.clockRawTime = rawTime;
            self.clockRawWall = tickNow;
        }
        if (tickNow - self.clockRawWall < 0.2) {
            currentTime = self.clockRawTime + (tickNow - self.clockRawWall);
        } else {
            currentTime = self.clockRawTime;
        }
        g_currentPlaybackTime = currentTime;
    } else {
        currentTime = g_currentPlaybackTime;
    }

    // Apply per-song timing offset
    if (g_currentVideoID.length) {
        double offset = YTMULyricsOffsetForVideoID(g_currentVideoID);
        if (offset != 0.0) {
            currentTime += offset;
        }
    }

    if (currentTime <= 0) return;

    // Multi-line active set: every line whose [start, end) window covers
    // now lights up, so overlapping payloads (duets, backing vocals, TTML
    // with explicit durations past the next start) highlight 2+ lines at
    // once. Sequential line-timed lyrics still collapse to a single line
    // because each line ends where the next starts.
    double nowMs = currentTime * 1000.0;
    NSIndexSet *newActive = [self ytmu_activeIndexesAtMs:nowMs];
    NSInteger newIndex = (NSInteger)newActive.lastIndex;
    if (newIndex == NSNotFound) newIndex = -1;
    // The distance ladder's anchor when nothing is sung. An inter-line gap
    // empties the active set, and anchoring the ladder on -1 there turned every
    // row four or more past the finished line to alpha 0 -- the reader watched
    // the not-yet-sung lines vanish until the next line lit. The finished line
    // is the anchor instead: it holds the ladder's bright step while nothing
    // sings, exactly where the eye just was.
    if (newIndex >= 0) self.ytmuLastSungRow = newIndex;
    NSInteger ladderAnchor = (newIndex >= 0) ? newIndex : self.ytmuLastSungRow;
    NSIndexSet *oldActive = self.activeIndexes ?: [NSIndexSet indexSet];
    NSInteger oldIndex = self.currentIndex;

    if (![newActive isEqualToIndexSet:oldActive]) {
        self.activeIndexes = newActive;
        self.currentIndex = newIndex;

        NSMutableIndexSet *deactivated = [oldActive mutableCopy];
        [deactivated removeIndexes:newActive];
        NSMutableIndexSet *activated = [newActive mutableCopy];
        [activated removeIndexes:oldActive];
        for (NSUInteger i = [deactivated firstIndex]; i != NSNotFound; i = [deactivated indexGreaterThanIndex:i]) {
            YTMULyricsCell *oldCell = [self.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)i inSection:0]];
            if (oldCell) {
                [self configureCell:oldCell atIndex:(NSInteger)i isActive:NO currentTime:currentTime];
            }
            // Leaving the active set finishes the reveal: a line must never be
            // left half-typed behind the reader.
            [self ytmu_typeRow:(NSInteger)i activate:NO];
        }
        for (NSUInteger i = [activated firstIndex]; i != NSNotFound; i = [activated indexGreaterThanIndex:i]) {
            YTMULyricsCell *newCell = [self.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)i inSection:0]];
            if (newCell) {
                [self configureCell:newCell atIndex:(NSInteger)i isActive:YES currentTime:currentTime];
                NSDictionary *nl = self.lyrics[i];
                BOOL wordSynced = [nl[@"wordSynced"] boolValue] && [(NSArray *)nl[@"parts"] count] > 0;
                if (!wordSynced) {
                    YTMUTriggerBeatHaptic();
                }
                // The arrival motion, and it differs by payload the way braccato's
                // own themes differ:
                //   word-synced -> NO pop. The row's arrival gesture is the
                //     per-word sway driven in -applyWordColorsToCell, and a pop
                //     under it would fight the mask for 0.28s.
                //   line-synced -> the restrained pop, on BOTH label copies so
                //     the dim base and the bright reveal scale as one. That also
                //     fixes the old restriction: scaling the base label used to
                //     be skipped on word-synced rows because applyWordColors
                //     repaints it every tick, but a transform rides on top of
                //     that repaint and is dropped by the next configure.
                if (UIAccessibilityIsReduceMotionEnabled()) {
                    [newCell ytmu_fadeHighlightTo:1.0 duration:0.0];
                } else if (wordSynced) {
                    // NO arrival fade on a word-synced row, and this is the fix for
                    // the flash on every line change.
                    //
                    // -ytmu_beginHighlightArrivalWithDuration primes the reveal
                    // layer to opacity ZERO and fades it up over 0.33s. On a
                    // line-synced row that reads as an arrival, because nothing
                    // else moves. On a word-synced row the MASK is already empty
                    // at the line's start and opens across the line as it is sung,
                    // so fading the bright copy in from nothing on top of it just
                    // made the whole line pulse once per line -- twice a second on
                    // a fast song. The reveal IS the arrival here.
                    [newCell ytmu_fadeHighlightTo:1.0 duration:0.0];
                } else {
                    [newCell ytmu_arrivalPop];
                }
            }
            // Starts the letter-by-letter reveal of the translation under the
            // new current line (no-op when the typewriter is off).
            [self ytmu_typeRow:(NSInteger)i activate:YES];
        }

        if (newIndex >= 0 && newIndex < self.lyrics.count) {
            // Auto-focus is OFF once the reader has scrolled, and stays off until
            // they tap. It used to be guarded only by isDragging/decelerating,
            // which is true for the length of a flick and false the moment it ends
            // -- so the next line change yanked the view back to the sung line and
            // whatever they had scrolled to was gone. There was no scroll delegate
            // at all, which is why there was nothing to remember the gesture.
            if (!self.userScrolledLyrics &&
                !self.tableView.isDragging && !self.tableView.isDecelerating &&
                !self.tableView.isTracking) {
                // Near: smooth-scroll with the song. Far (tap-jump / seek):
                // jump instantly instead of stacking competing animated
                // scrolls, which reads as jank on old phones. Same rule for
                // the tap-to-seek path (ytmu_scrollToRow:instant: owns both).
                BOOL far = (oldIndex >= 0 && labs(newIndex - oldIndex) > 3);
                [self ytmu_scrollToRow:newIndex instant:far];
            }
        }
        // Distance ladder, over every visible row rather than a band around the
        // sung line: a seek moves the active line by twenty rows at once, and a
        // band would leave the rows in between holding whatever brightness the
        // last pass through the band gave them. The anchor is the finished line
        // when the active set is empty (see ladderAnchor above), never -1.
        //
        // Free scroll is a READER state: while the user is touching the list
        // the ladder stands down and every visible row sits at full ink. The
        // old code kept applying it, and the alpha is measured against the
        // SUNG line, so a row the reader scrolled to -- ten rows from the
        // anchor -- sat at a distant step's alpha and read as "lines vanish
        // while scrolling". The next tick after release re-applies the ladder.
        if (self.tableView.isTracking || self.tableView.isDragging ||
            self.tableView.isDecelerating) {
            for (UITableViewCell *visible in self.tableView.visibleCells) {
                if (![visible isKindOfClass:[YTMULyricsCell class]]) continue;
                [(YTMULyricsCell *)visible ytmu_setDistanceAlpha:1.0];
            }
        } else {
            for (UITableViewCell *visible in self.tableView.visibleCells) {
                if (![visible isKindOfClass:[YTMULyricsCell class]]) continue;
                NSIndexPath *ip = [self.tableView indexPathForCell:visible];
                if (!ip) continue;
                NSInteger distance = labs((NSInteger)ip.row - ladderAnchor);
                NSInteger step = MIN(distance, YTMUDistanceLadderSteps);
                [(YTMULyricsCell *)visible ytmu_setDistanceAlpha:YTMUDistanceAlphaForStep(step)];
            }
        }
    } else if (newActive.count > 0) {
        // Same set: keep every active word-synced wipe advancing.
        for (NSUInteger i = [newActive firstIndex]; i != NSNotFound; i = [newActive indexGreaterThanIndex:i]) {
            YTMULyricsCell *cell = [self.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)i inSection:0]];
            if (cell) {
                NSDictionary *lyric = self.lyrics[i];
                if ([self ytmuIsInstrumentalLyric:lyric]) {
                    // A long break's dots breathe on the media clock: a paused
                    // clock holds them, a seek re-lands them, both for free.
                    [cell ytmu_tickBreakDotsAtMs:nowMs];
                } else if ([lyric[@"wordSynced"] boolValue] && [(NSArray *)lyric[@"parts"] count] > 0) {
                    // The cue rides along on this call -- -applyWordColorsToCell
                    // ticks it first, on the cue's own timings.
                    [self applyWordColorsToCell:cell lyric:lyric index:(NSInteger)i currentTime:currentTime force:NO];
                } else if (cell.cueLyric) {
                    // A LINE-synced row never reaches -applyWordColorsToCell, and
                    // an LRC [bg:] cue has parts on exactly those rows: the
                    // backing vocal was static there because the only thing that
                    // ticked it was the lead's own wipe.
                    [self ytmu_tickCueForCell:cell nowMs:nowMs];
                }
            }
        }
    }
    // Typewriter: advances every row still revealing. Runs last so a line that
    // became current in THIS tick starts moving in the same frame instead of
    // sitting invisible for one (configureCell above dropped its mask).
    [self ytmu_typeStep];
    // The tick's own cost, stamped here so it covers the whole body.
    //
    // This is the SECOND measurement and the first one was wrong in a way worth
    // remembering: it timed the gap between consecutive ticks, which on a steady
    // 60Hz link is 16.66ms every time -- it re-derived the frame rate and could
    // not tell a slow tick from a throttled one. The device proved it:
    // `tick=16.66ms` on a 60fps reading is the interval, not the work.
    //
    // Only the full path is stamped. Every early return above is a CHEAP path
    // (no lyrics, not synced), so leaving them unstamped cannot hide the cost
    // that matters, and it keeps this out of five return sites.
    if (self.fpsBodyStart > 0.0) {
        double ms = (CACurrentMediaTime() - self.fpsBodyStart) * 1000.0;
        if (ms >= 0.0 && ms < 200.0) {
            self.fpsTickMsTotal += ms;
            if (ms > self.fpsTickMsMax) self.fpsTickMsMax = ms;
            self.fpsTickSamples++;
        }
    }
}

- (void)forceReloadLyrics {
    if (!g_currentVideoID) return;

    if (g_lyricsCache) {
        [g_lyricsCache removeObjectForKey:g_currentVideoID];
    }
    self.lyrics = @[];
    // A cleared payload must not leave the previous song's windows in the
    // table the tick scans.
    [self ytmu_rebuildTimingTable];
    [self.tableView reloadData];
    // Reload invalidates anything the switcher knew: candidates, index,
    // and per-song metadata all refill from the fresh fetch.
    self.providerCandidates = nil;
    self.providerIndex = -1;
    [g_ytmuProviderMenuCache removeObjectForKey:g_currentVideoID];
    self.providerMetaVideoID = nil;
    self.providerDataVideoID = nil;
    YTMUProviderLyricsDrop(g_currentVideoID);
    [self ytmu_refreshProviderSwitcher];
    self.lastProvider = nil;
    self.lastSongTitle = nil;
    self.lastSongArtist = nil;
    self.songMetaVideoID = nil;
    [self ytmu_requestSongMetaForVideo:g_currentVideoID];
    [self ytmu_loadProviderMetaForVideo:g_currentVideoID];
    self.clockRawTime = 0;
    self.clockRawWall = 0;
    self.activeIndexes = nil;
    YTMUResetScrollTracking();

    UILabel *statusLabel = [self.tableView.tableHeaderView viewWithTag:8888];
    statusLabel.text = @"Force Reloading...";

    g_globalLoadingInFlight = YES;
    g_globalLoadingVideoID = g_currentVideoID;
    g_loadingSince = [NSDate date];
    self.isLoading = YES;
    self.loadingVideoID = g_currentVideoID;
    self.loadingSince = [NSDate date];
    // The cover is re-asked for (the request guard keys on the song, and a
    // force reload must not skip the re-sample that re-keys the ink), and the
    // display intent follows the song being reloaded.
    self.artworkVideoID = g_currentVideoID;
    objc_setAssociatedObject(self, &s_ytmuArtRequestKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [self ytmu_requestArtworkOnce:g_currentVideoID];

    // Force still forces; it just no longer waits on Turnstile. force=1 makes
    // the server re-race every provider, and the server pool supplies the JWT.
    // The id is snapshotted here (the old timeout branch re-read the global up
    // to 10s later) and fetchFullLyricsForVideo: validates it against
    // loadingVideoID, which was just set to the same value above.
    [self ytmu_startFullFetchForVideoID:g_currentVideoID force:YES from:@"force"];
}

- (void)updateLyrics:(NSArray *)newLyrics {
    NSUInteger previousLineCount = self.lyrics.count;
    self.lyrics = newLyrics;
    // The tick's scan reads this and nothing else, so it has to be rebuilt
    // wherever the payload is replaced -- here, and at every `self.lyrics = @[]`
    // (a cleared table must not leave the previous song's windows behind).
    [self ytmu_rebuildTimingTable];

    // One type size per song, so rows never resize mid-song, chosen as the largest
    // size at which the LONGEST line fits in YTMULyricMaxLinesPerRow rows at the
    // width this panel actually has. Set before reloadData.
    //
    // This used to scale from a CHARACTER count, which is not the same question
    // and got both directions wrong: 28 CJK glyphs at 28pt fill the row and wrap
    // while 28 Latin characters do not, so one count meant two different widths.
    // And nothing in it ever asked how many lines the text came out as -- which is
    // exactly why a long line still wrapped to three. It is measured now: real
    // font, real width, line count read back from TextKit.
    CGFloat fitWidth = [self ytmu_lyricRowWidth];
    if (fitWidth > 0.0) {
        s_lyricFontSize = [self ytmu_fitFontSizeForLines:newLyrics rowWidth:fitWidth];
        self.fittedRowWidth = fitWidth;
    } else {
        // No layout yet (a payload arriving before the first pass). The maximum
        // is the safe answer -- it is what every short line wants -- and the first
        // layout pass re-fits via -ytmu_refitFontSizeForCurrentWidth.
        s_lyricFontSize = YTMULyricsStyleFontMax();
        self.fittedRowWidth = 0.0;
    }

    BOOL hasTimestamp = NO;
    for (NSDictionary *l in newLyrics) {
        if ([l[@"time"] doubleValue] > 0.0 || [l[@"startTimeMs"] doubleValue] > 0.0) {
            hasTimestamp = YES;
            break;
        }
    }
    self.isSynced = hasTimestamp;
    if (!self.isSynced) {
        self.currentIndex = -1;
    }
    self.activeIndexes = nil;
    self.lastColorKey = nil;
    // A stale anchor belongs to the previous song; the ladder must not dim the
    // new song's rows against it before the first line lights.
    self.ytmuLastSungRow = -1;
    // Every row back to full brightness. The distance ladder is only re-applied
    // on an activation CHANGE, so without this a song that follows a synced one
    // inherits the previous song's faded rows and shows nothing at all.
    for (UITableViewCell *visible in self.tableView.visibleCells) {
        if ([visible isKindOfClass:[YTMULyricsCell class]]) {
            [(YTMULyricsCell *)visible ytmu_setDistanceAlpha:1.0];
        }
    }
    self.cachedWordLayoutKey = nil;
    self.cachedWordRects = nil;

    // The cover belongs to the song the art path is aimed at (the display
    // intent, not loadingVideoID -- see ytmu_artworkTargetVideoID). Keyed on the
    // request guard as well, so a "Waiting..." fetch path (which returns before
    // the load) still gets its cover from here exactly once.
    NSString *artVid = [self ytmu_artworkTargetVideoID];
    if (artVid.length) {
        NSString *asked = objc_getAssociatedObject(self, &s_ytmuArtRequestKey);
        if (!(asked.length && [asked isEqualToString:artVid])) {
            if (!self.loadingVideoID) self.loadingVideoID = artVid;
            [self ytmu_requestArtworkOnce:artVid];
        }
    }

    // Song change (portrait sheet and landscape share this table): dissolve
    // instead of a hard reload so row-height changes don't jump.
    NSString *vid = self.loadingVideoID ?: g_currentVideoID;
    BOOL songChanged = vid.length && ![vid isEqualToString:self.displayedVideoID];
    self.displayedVideoID = [vid copy];
    // Reveal bookkeeping is per row index, so it only survives a payload that
    // keeps the same song AND the same line count -- a streamed `raw` payload
    // followed by `final` must not restart lines that are already typing.
    if (songChanged || newLyrics.count != previousLineCount) {
        [self ytmu_typeResetAll];
    }
    if (songChanged && newLyrics.count > 0) {
        [UIView transitionWithView:self.tableView duration:0.28
                           options:UIViewAnimationOptionTransitionCrossDissolve
                        animations:^{ [self.tableView reloadData]; }
                        completion:nil];
    } else {
        [self.tableView reloadData];
    }

    // A closed instance must not come back. Everything above still runs (the
    // rows are kept warm for the next open), but the un-hide below is the one
    // line that puts a view the user just dismissed back on screen.
    if (YTMUIsClosedByRotation(self)) {
        sendDebugLog(@"[MUSIC] lyrics payload landed on a closed view, staying hidden");
        return;
    }
    if (newLyrics.count > 0 && (self.isModal || YTMULyricsPreference(@"lyricsAlwaysOn", YES))) {
        self.view.hidden = NO;
        [self ytmu_assertOnTop];
    }
    // A live push that lands mid-song must not wait for the next display-link
    // tick to light the highlight: activeIndexes/classes were just nilled, so
    // pull the tick once NOW against the new payload. vc=%p is in the log so a
    // sibling instance eating a stream (modal vs embedded panel) is provable
    // from a dump instead of guessed at.
    sendDebugLog([NSString stringWithFormat:@"[MUSIC] lyrics applied vc=%p rows=%lu synced=%d typewriter=%d",
                  (void *)self, (unsigned long)newLyrics.count, self.isSynced, self.typewriterLive]);
    [self updatePlaybackTime];
}

// The song's type size: the largest size in [min, max] at which no line of the
// lyric needs more than YTMULyricMaxLinesPerRow rows.
//
// Only the lines that WRAP are candidates, and only the ones still too tall are
// re-measured on each step down. Two consequences worth keeping:
//   * "longest" here means longest once laid out, not longest string -- a 40-char
//     Latin line and a 16-char CJK line can measure alike, and fitting by string
//     length shrinks a whole song for nothing;
//   * wrapping is not linear in the size, so the candidate set is carried down
//     rather than recomputed: a line that wrapped at 24pt can stop wrapping at
//     23.5, and then a DIFFERENT line is the worst case.
- (CGFloat)ytmu_fitFontSizeForLines:(NSArray *)lyrics rowWidth:(CGFloat)rowWidth {
    return YTMUFitFontSizeForLines(lyrics, rowWidth);
}

// The width a lyric row draws into: the table's width less the cell's gutters.
// Zero before the first layout pass, and the caller falls back to the maximum
// size rather than guessing at one.
- (CGFloat)ytmu_lyricRowWidth {
    CGFloat w = CGRectGetWidth(self.tableView.bounds);
    if (w <= 0.0) return 0.0;
    return MAX(80.0, w - YTMULyricGutterLeading() - YTMULyricGutterTrailing());
}

// Re-fit after the row's WIDTH changed -- a rotation, or the first pass -- and
// only then. The fit is measured, so re-measuring every line of a long song on
// every layout pass would be its own kind of waste; `fittedRowWidth` is what
// tells the two apart.
- (void)ytmu_refitFontSizeForCurrentWidth {
    if (self.lyrics.count == 0) return;
    CGFloat w = [self ytmu_lyricRowWidth];
    if (w <= 0.0) return;
    if (fabs(w - self.fittedRowWidth) < 0.5) return;
    self.fittedRowWidth = w;
    CGFloat size = [self ytmu_fitFontSizeForLines:self.lyrics rowWidth:w];
    // Compared rather than assigned: an unchanged size must not mark the cells.
    if (fabs(size - s_lyricFontSize) < 0.01) return;
    s_lyricFontSize = size;
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.lyrics.count;
}

// There was no scroll delegate here at all, so a flick had no effect the moment it
// ended. `dragging`/`tracking` is what separates a finger from our own
// programmatic scroll, and a deceleration on its own is never enough -- momentum
// from a programmatic setContentOffset can look exactly like a finger's.
//
// Once the reader has scrolled, the panel stops following the song until they tap
// (see -ytmu_endUserScrollLock). The tap is a recogniser on the TABLE with
// cancelsTouchesInView off, so a tap on a word still seeks AND hands focus back --
// both are deliberate actions and the reader asked for "tap again and it follows".
- (void)ytmu_endUserScrollLock {
    if (!self.userScrolledLyrics) return;
    self.userScrolledLyrics = NO;
    // Snap back to the sung line now, not on the next change, so the tap reads as
    // "take me back" rather than "start following again somewhere else".
    [self ytmu_scrollToRow:self.currentIndex instant:YES];
}
- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    if (scrollView != self.tableView) return;
    self.userScrolledLyrics = YES;
    // The reader state starts at touch-down, not at the next tick: brighten
    // what is on screen now, or the first frames of the drag still wear the
    // ladder's dim (the tick only runs on playback-time updates).
    for (UITableViewCell *visible in self.tableView.visibleCells) {
        if (![visible isKindOfClass:[YTMULyricsCell class]]) continue;
        [(YTMULyricsCell *)visible ytmu_setDistanceAlpha:1.0];
    }
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return UITableViewAutomaticDimension;
}
- (CGFloat)tableView:(UITableView *)tableView estimatedHeightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return YTMUEstimatedRowHeight(self.lyrics, indexPath.row,
                                  CGRectGetWidth(tableView.bounds));
}

- (NSString *)normalizedLyricText:(NSString *)raw {
    return YTMUNormalizedLyricText(raw);
}

// The text of a line's background cue or romanization, ready to draw.
//
// Two rules that are not obvious:
//   * a `parts` array wins over `text`, because the device REBUILDS the display
//     string from parts everywhere else (see -wbwDisplayTextForLyric), and a
//     cue whose parts still carried the source's brackets drew them;
//   * a cue is never translated, so `translated` is deliberately not consulted
//     here even though a translation may exist for the line.
- (NSString *)ytmu_subRowText:(NSDictionary *)lyric key:(NSString *)key {
    return YTMUSubRowText(lyric, key);
}

- (NSString *)wbwDisplayTextForLyric:(NSDictionary *)lyric ranges:(NSArray **)outRanges {
    return YTMUWBWDisplayText(lyric, outRanges);
}

- (UIBezierPath *)maskPathForWordRange:(NSRange)r inLayoutManager:(NSLayoutManager *)lm textContainer:(NSTextContainer *)tc fraction:(double)frac {
    NSRange glyphs = [lm glyphRangeForCharacterRange:r actualCharacterRange:NULL];
    CGRect b = [lm boundingRectForGlyphRange:glyphs inTextContainer:tc];
    if (frac < 1.0) b.size.width *= MAX(frac, 0.0);
    return [UIBezierPath bezierPathWithRect:CGRectInset(b, -1, -2)];
}

// Appends the boxes of every word already finished, in order, and returns the x
// the reveal has reached (in mirrored space when `rtl`, so the caller's one
// direction of travel covers both).
//
// Two rules this exists to enforce, both of them about the reveal being a
// PREFIX of the line:
//
//   * a word whose text could not be located in the display string leaves a hole,
//     and a hole in the middle of the sung region reads as the highlight having
//     jumped backwards (the device screenshots showed white, grey, then white
//     again inside one line). The gap is filled instead -- but only when it is
//     narrow, because on a wrapped line the gap between the last word of one
//     visual line and the first of the next is nearly the full width, and
//     filling THAT would paint a block over the row in between;
//   * a box that reaches back behind the previous one is trimmed to it, so two
//     overlapping ranges can never light a later word early.
//
// The third rule is the one the device screenshots exposed ("only the last
// word lit"): the ladder is per VISUAL line. TextKit restarts each wrapped
// line at x = 0, so the first rect of line 2 sits left of the edge line 1
// ended on; the old trim (`x0 = MAX(minX, edge)`) then appended nothing for
// it, and every word of the second visual line stayed dim until the cursor
// passed the end and the whole row was force-revealed. A rect on a different
// y restarts the ladder instead of being trimmed against the last one.
static CGFloat YTMUAppendRevealedWords(UIBezierPath *path, NSArray *rects, NSInteger upTo,
                                       BOOL rtl, CGFloat width) {
    CGFloat edge = 0.0;
    CGFloat lineY = 0.0;
    BOOL haveEdge = NO;
    for (NSInteger i = 0; i < upTo && i < (NSInteger)[rects count]; i++) {
        CGRect b = [[rects objectAtIndex:(NSUInteger)i] CGRectValue];
        if (CGRectIsNull(b) || CGRectIsEmpty(b)) continue;
        if (rtl) b = CGRectMake(width - CGRectGetMaxX(b), CGRectGetMinY(b), b.size.width, b.size.height);
        if (haveEdge && fabs(CGRectGetMinY(b) - lineY) > 10.0) haveEdge = NO;
        if (!haveEdge) { edge = CGRectGetMinX(b); haveEdge = YES; }
        else {
            CGFloat gap = CGRectGetMinX(b) - edge;
            if (gap > 0.5 && gap <= CGRectGetWidth(b) * 3.0 && gap <= width * 0.5) {
                [path appendPath:[UIBezierPath bezierPathWithRect:
                    CGRectMake(edge, CGRectGetMinY(b), gap, CGRectGetHeight(b))]];
            }
        }
        CGFloat x0 = MAX(CGRectGetMinX(b), edge);
        CGFloat x1 = CGRectGetMaxX(b);
        if (x1 > x0) {
            [path appendPath:[UIBezierPath bezierPathWithRect:
                CGRectMake(x0, CGRectGetMinY(b), x1 - x0, CGRectGetHeight(b))]];
            edge = x1;
        }
        lineY = CGRectGetMinY(b);
    }
    return haveEdge ? edge : 0.0;
}

- (void)applyWordColorsToCell:(YTMULyricsCell *)cell lyric:(NSDictionary *)lyric index:(NSInteger)index currentTime:(double)currentTime force:(BOOL)force {
    YTMUApplyWordColorsToCell(cell, lyric, index, currentTime, force, self.view);
}

// The cue's tick. One entry point for every caller, and a no-op for the rows
// that have no cue -- which is the overwhelming majority, so the cost of asking
// is a nil check.
- (void)ytmu_tickCueForCell:(YTMULyricsCell *)cell nowMs:(double)nowMs {
    YTMUTickCueForCell(cell, nowMs, self.view);
}

// The cue's own wipe. Separate from the vocal line's on purpose: it is a
// different string in a different size with its own `parts`, so it gets its own
// layout pass, its own rect cache and its own mask. Reuses the same prefix rule
// (YTMUAppendRevealedWords), so a cue cannot light up out of order either.
//
// The partial word is drawn as a hard edge rather than a feather: the vocal
// line's moving edge is what the eye follows, and a second one on a 13pt
// annotation competes with it.
- (void)ytmu_applyCueWipeToCell:(YTMULyricsCell *)cell
                        nowMs:(double)nowMs
                      cueWord:(NSInteger)cueWord
                      cueFrac:(double)cueFrac {
    if (!cell.cueLyric) return;
    CGFloat width = CGRectGetWidth(cell.bgWipeLabel.bounds);
    if (width <= 0) return;

    NSArray *cueRanges = nil;
    NSString *cueDisplay = [self wbwDisplayTextForLyric:cell.cueLyric ranges:&cueRanges];
    // The alignment is in the key because the cue inherits the row's voice
    // alignment, and a right-aligned duet row lays the same string out at a
    // different x: rects cached under the old alignment would light the wrong
    // words.
    NSString *layoutKey = [NSString stringWithFormat:@"%ld|%.1f|%ld|%@", (long)cell.cueRowIndex,
                           (double)width, (long)cell.ytmu_textAlign, cueDisplay];
    if (![layoutKey isEqualToString:cell.cachedCueLayoutKey]) {
        UIFont *font = cell.bgWipeLabel.font ?: [UIFont systemFontOfSize:YTMULyricCueFontSize()];
        // Same rule as the lead line's copies (YTMULyricTextAttributes): the
        // measuring stack and the label must lay the string out with the same
        // attributes, alignment included, or a right-aligned duet row lights
        // the mirror of the words its cue is singing.
        cell.bgWipeLabel.attributedText = [[NSAttributedString alloc]
            initWithString:cueDisplay
                attributes:YTMULyricTextAttributes(font, cell.ytmu_textAlign,
                                                   YTMULyricInk(0.5, 0.45, self.view))];

        NSTextStorage *ts = [[NSTextStorage alloc] initWithString:cueDisplay
            attributes:YTMULyricTextAttributes(font, cell.ytmu_textAlign, UIColor.blackColor)];
        NSLayoutManager *lm = [[NSLayoutManager alloc] init];
        NSTextContainer *tc = [[NSTextContainer alloc] initWithSize:CGSizeMake(width, CGFLOAT_MAX)];
        tc.lineFragmentPadding = 0;
        tc.maximumNumberOfLines = 0;
        tc.lineBreakMode = NSLineBreakByWordWrapping;
        [lm addTextContainer:tc];
        [ts addLayoutManager:lm];
        [lm ensureLayoutForTextContainer:tc];

        NSMutableArray *rects = [NSMutableArray arrayWithCapacity:[cueRanges count]];
        for (NSValue *v in cueRanges) {
            NSRange r = [v rangeValue];
            if (r.location == NSNotFound || r.length == 0) {
                [rects addObject:[NSValue valueWithCGRect:CGRectNull]];
                continue;
            }
            NSRange glyphs = [lm glyphRangeForCharacterRange:r actualCharacterRange:NULL];
            CGRect b = [lm boundingRectForGlyphRange:glyphs inTextContainer:tc];
            [rects addObject:[NSValue valueWithCGRect:CGRectInset(b, -1, -1)]];
        }
        cell.cachedCueRects = rects;
        cell.cachedCueLayoutKey = layoutKey;
    }

    NSInteger cueCount = (NSInteger)[cell.cachedCueRects count];
    if (cueCount <= 0) return;
    BOOL rtl = cell.bgWipeLabel.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    UIBezierPath *cuePath = [UIBezierPath bezierPath];
    if (cueWord >= cueCount) {
        // Past the last word: the backing vocal has sung the whole cue, so the
        // bright copy stays. Same as the vocal line's end state.
        [cuePath appendPath:[UIBezierPath bezierPathWithRect:cell.bgWipeLabel.bounds]];
    } else {
        if (cueWord > 0) {
            YTMUAppendRevealedWords(cuePath, cell.cachedCueRects, cueWord, rtl, width);
        }
        CGRect wordRect = [cell.cachedCueRects[cueWord] CGRectValue];
        if (!CGRectIsNull(wordRect)) {
            CGFloat f = MIN(1.0, MAX(0.0, cueFrac));
            CGRect solid = wordRect;
            solid.size.width *= f;
            if (rtl) solid.origin.x = CGRectGetMaxX(wordRect) - solid.size.width;
            if (solid.size.width > 0.0) {
                [cuePath appendPath:[UIBezierPath bezierPathWithRect:solid]];
            }
        }
    }

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    cell.bgWipeMask.frame = cell.bgWipeLabel.bounds;
    cell.bgWipeMask.path = cuePath.CGPath;
    [CATransaction commit];
}

- (CGFloat)wipeProgressForLyricAtIndex:(NSInteger)index currentTime:(double)currentTime {
    return YTMUWipeProgressForLyricAtIndex(self.lyrics, index, currentTime);
}

- (BOOL)ytmuIsInstrumentalLyric:(NSDictionary *)lyric {
    return YTMUIsInstrumentalLyric(lyric);
}

// Which side of the row a line belongs on, from the per-line `singer` index
// (0-based, into the ttm:agent person list in declaration order) and `duet` for
// a group agent. Both are already on the wire -- server/parsers_ttml.py emits
// them from ttm:agent (commit 72225e9) -- so a duet moves its lines onto their
// own side. That was the user's call, made in place of the three label designs
// that were offered -- and then they asked for the label back as a setting, so
// both ship. See the block comment above for why the label half is gone.
//
// GATED ON THE PREF here, and this is the single point that keeps the two modes
// exclusive: in label mode (or off) it returns Natural, so a row is never both
// right-aligned AND carrying a "Singer 2" marker.

// Does this payload distinguish voices AT ALL? A solo track declares exactly one
// person agent, so every line is singer 0, and printing "Singer 1" above all 50
// of them would be noise rather than information. Cached per array identity
// because -configureCell runs on every activation change and every scroll.
//
// The static holds the last payload's array for the life of the process. That is
// one lyrics array, and it is what the open sheet is holding anyway.
- (BOOL)ytmu_payloadHasMultipleVoices {
    return YTMUPayloadHasMultipleVoices(self.lyrics);
}

// The marker for this row, or nil when the row does not start a new vocal run.
// Printed on a voice CHANGE, not on every line: Die With A Smile changes voice 18
// times across 50 lines, and a label on all 50 would bury the lyrics.
- (NSString *)ytmu_singerMarkerForRow:(NSInteger)index {
    return YTMUSingerMarkerForRow(self.lyrics, index);
}

- (void)configureCell:(YTMULyricsCell *)cell atIndex:(NSInteger)index isActive:(BOOL)isActive currentTime:(double)currentTime {
    YTMUConfigureLyricCell(cell, self.lyrics, index, isActive, currentTime,
                           self.isSynced, self.view, self.tableView);
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    YTMULyricsCell *cell = [tableView dequeueReusableCellWithIdentifier:@"YTMULyricsCell" forIndexPath:indexPath];

    double currentTime = 0;
    if (g_activePlayer && [g_activePlayer respondsToSelector:@selector(currentVideoMediaTime)]) {
        currentTime = [g_activePlayer currentVideoMediaTime];
    } else {
        currentTime = g_currentPlaybackTime;
    }

    // Apply per-song timing offset
    if (g_currentVideoID.length) {
        double offset = YTMULyricsOffsetForVideoID(g_currentVideoID);
        if (offset != 0.0) {
            currentTime += offset;
        }
    }

    BOOL isActive = NO;
    if (self.isSynced && indexPath.row >= 0 && indexPath.row < self.lyrics.count) {
        if (self.activeIndexes && self.activeIndexes.count > 0) {
            isActive = [self.activeIndexes containsIndex:(NSUInteger)indexPath.row];
        } else {
            isActive = (indexPath.row == self.currentIndex);
        }
    }
    [self configureCell:cell atIndex:indexPath.row isActive:isActive currentTime:currentTime];

    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (!self.isSynced) return;

    NSDictionary *lyric = self.lyrics[indexPath.row];
    NSNumber *time = lyric[@"time"];
    double seekBase = time ? [time doubleValue] : -1;
    if (seekBase < 0) seekBase = [lyric[@"startTimeMs"] doubleValue] / 1000.0;

    if (seekBase >= 0) {
        double seekTime = seekBase;
        // Adjust for per-song offset
        if (g_currentVideoID.length) {
            double offset = YTMULyricsOffsetForVideoID(g_currentVideoID);
            if (offset != 0.0) {
                seekTime -= offset;
            }
        }
        [[NSNotificationCenter defaultCenter] postNotificationName:@"YTMUSeekToTime" object:@(seekTime)];

        NSIndexSet *oldActive = self.activeIndexes ?: [NSIndexSet indexSet];
        self.currentIndex = indexPath.row;
        g_currentPlaybackTime = seekTime;
        // Rebase the extrapolated clock too, or the next tick extrapolates
        // from the pre-seek sample and snaps the highlight back.
        self.clockRawTime = seekTime;
        self.clockRawWall = CACurrentMediaTime();

        double nowMs = seekTime * 1000.0;
        if (g_currentVideoID.length) {
            nowMs += YTMULyricsOffsetForVideoID(g_currentVideoID) * 1000.0;
        }
        NSIndexSet *newActive = [self ytmu_activeIndexesAtMs:nowMs];
        if (newActive.count == 0) {
            newActive = [NSIndexSet indexSetWithIndex:(NSUInteger)indexPath.row];
        }
        self.activeIndexes = newActive;
        NSMutableIndexSet *deactivated = [oldActive mutableCopy];
        [deactivated removeIndexes:newActive];
        for (NSUInteger i = [deactivated firstIndex]; i != NSNotFound; i = [deactivated indexGreaterThanIndex:i]) {
            YTMULyricsCell *oldCell = [self.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)i inSection:0]];
            if (oldCell) {
                [self configureCell:oldCell atIndex:(NSInteger)i isActive:NO currentTime:g_currentPlaybackTime];
            }
        }
        for (NSUInteger i = [newActive firstIndex]; i != NSNotFound; i = [newActive indexGreaterThanIndex:i]) {
            YTMULyricsCell *newCell = [self.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)i inSection:0]];
            if (newCell) {
                [self configureCell:newCell atIndex:(NSInteger)i isActive:YES currentTime:g_currentPlaybackTime];
                // Same arrival as the tick's, so a tap-to-seek lights the line it
                // lands on rather than snapping it -- and, as in the tick, a
                // word-synced row gets NO arrival fade at all (see the note there).
                NSDictionary *target = self.lyrics[indexPath.row];
                BOOL targetWbw = [target[@"wordSynced"] boolValue] &&
                                 [(NSArray *)target[@"parts"] count] > 0;
                if (targetWbw || UIAccessibilityIsReduceMotionEnabled()) {
                    [newCell ytmu_fadeHighlightTo:1.0 duration:0.0];
                } else {
                    [newCell ytmu_beginHighlightArrivalWithDuration:YTMUHighlightFadeInDuration];
                }
            }
        }
        // Same distance ladder as the tick, for the same reason: a tap can move
        // the sung line twenty rows and a stale brightness would survive.
        for (UITableViewCell *visible in self.tableView.visibleCells) {
            if (![visible isKindOfClass:[YTMULyricsCell class]]) continue;
            NSIndexPath *ip = [self.tableView indexPathForCell:visible];
            if (!ip) continue;
            NSInteger distance = labs((NSInteger)ip.row - (NSInteger)indexPath.row);
            NSInteger step = MIN(distance, YTMUDistanceLadderSteps);
            [(YTMULyricsCell *)visible ytmu_setDistanceAlpha:YTMUDistanceAlphaForStep(step)];
        }
        // A tap is always a far jump: settle on the tapped line now, so the
        // next tick does not animate a scroll from the pre-tap position and
        // the pop and the scroll land together.
        [self ytmu_scrollToRow:indexPath.row instant:YES];
    }
}

@end


// The globals resolve from are only seeded by the activation/position hooks
// (LyricsCore.x), and g_activePlayer is weak: it dies with the carousel page
// that owned it. The 15:40:59 merged-page dump has a live
// YTPlayerViewController in the hierarchy with BOTH globals empty while the
// mini bar is playing, so a chip tap then resolved nil, the fresh modal
// never fetched, and its completion wrote "No video playing" over a playing
// song. Walk the live hierarchy for the player itself as the last resort
// (class matched by name: Logos shares no classes across TUs), and seed the
// globals the same way the LyricsCore recovery does so every other reader
// agrees with the answer.
static NSString *YTMUHierarchyVideoID(void) {
    UIViewController *root = [UIApplication sharedApplication].keyWindow.rootViewController;
    if (!root) return nil;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIViewController *vc = stack.lastObject;
        [stack removeLastObject];
        if ([NSStringFromClass([vc class]) isEqualToString:@"YTPlayerViewController"]) {
            NSString *vid = nil;
            @try {
                if ([vc respondsToSelector:@selector(currentVideoID)]) {
                    id v = [vc performSelector:@selector(currentVideoID)];
                    if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) vid = v;
                }
                if (!vid.length && [vc respondsToSelector:@selector(contentVideoID)]) {
                    id v = [vc performSelector:@selector(contentVideoID)];
                    if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) vid = v;
                }
            } @catch (NSException *e) { vid = nil; }
            if (vid.length) return vid;
        }
        [stack addObjectsFromArray:vc.childViewControllers];
        if (vc.presentedViewController) [stack addObject:vc.presentedViewController];
    }
    return nil;
}

static NSString *YTMUResolveVideoIDForOpen(NSString *fallback) {
    NSString *vid = YTMUResolveCurrentVideoID();
    if (vid.length) return vid;
    vid = YTMUHierarchyVideoID();
    if (vid.length) {
        if (![vid isEqualToString:g_currentVideoID]) {
            g_currentVideoID = [vid copy];
            [[NSNotificationCenter defaultCenter] postNotificationName:@"YTMUSongDidChange" object:g_currentVideoID];
        }
        return vid;
    }
    return fallback;
}

// Merged portrait open: a UIView in the player surface, never a
// controller. Defined below the fallback chain that also routes here.
static void YTMUOpenMergedLyricsInPlayer(UIViewController *fromVC);

// Post-tap fallback: present the bottom sheet when the native panel path did
// not put anything on screen. Retries three times at 0.2s, so it is a
// self-rescheduling chain too and needs the same cancellation as the landscape
// chain: the generation it was armed with must still be the current one.
// Merged portrait never reaches the sheet: it routes to the merged
// view in the player surface instead (no modal controller either).
static void __attribute__((unused)) YTMUAttemptFallbackPresent(NSString *resolvedVideoID, int attempt, NSUInteger generation) {
    if (generation != YTMUCurrentOrientationGeneration()) {
        sendDebugLog(@"[MUSIC] fallback present cancelled: a newer orientation decision won");
        return;
    }
    BOOL wantMerged = !YTMUIsInterfaceLandscape() &&
                      YTMULGFeatureEnabled(@"lyricsV2Enabled");
    if (g_mergedLyricsView && g_mergedLyricsView.window &&
        !g_mergedLyricsView.ytmu_isClosing) {
        NSString *vid = YTMUResolveVideoIDForOpen(resolvedVideoID);
        if (vid) [g_mergedLyricsView ytmu_fetchLyricsForVideo:vid];
        return;
    }
    if (isLyricsViewVisibleOnScreen()) {
        if (wantMerged) {
            // A leftover embedded panel (opened before the glass pref
            // flipped) collapses first, then the merged view opens in
            // the player surface.
            UIWindow *win = [UIApplication sharedApplication].keyWindow;
            UIView *embedded = win ? [win viewWithTag:9999] : nil;
            UIViewController *owner = embedded
                ? [embedded _viewControllerForAncestor] : nil;
            if ([owner isKindOfClass:[YTMULyricsViewController class]]) {
                YTMULyricsViewController *e = (YTMULyricsViewController *)owner;
                if (!e.isModal) [e dismissModal];
            }
            sendDebugLog(@"[MUSIC] merged: collapsed embedded panel, opening merged view");
            YTMUOpenMergedLyricsInPlayer(topMostViewController());
            return;
        }
        sendDebugLog(@"[MUSIC] Native lyrics panel already visible on screen, skipping fallback");
        return;
    }

    UIViewController *top = topMostViewController();
    if (!top) return;

    if ([top isKindOfClass:[YTMULyricsViewController class]] || [top.presentedViewController isKindOfClass:[YTMULyricsViewController class]]) {
        YTMULyricsViewController *existing = [top isKindOfClass:[YTMULyricsViewController class]]
            ? (YTMULyricsViewController *)top
            : (YTMULyricsViewController *)top.presentedViewController;
        NSString *existingVideoID = YTMUResolveVideoIDForOpen(resolvedVideoID);
        if (existingVideoID) [existing fetchLyricsForVideo:existingVideoID];
        return;
    }

    if (wantMerged) {
        YTMUOpenMergedLyricsInPlayer(top);
        return;
    }

    if (attempt < 3) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            YTMUAttemptFallbackPresent(resolvedVideoID, attempt + 1, generation);
        });
        return;
    }

    if (top.presentedViewController || top.isBeingPresented || top.isBeingDismissed) {
        sendDebugLog(@"[WARN] fallback suppressed: top view controller is busy presenting");
        return;
    }

    // Legacy sheet only (lyrics glass off or landscape): the stock
    // bottom sheet, exactly as before.
    sendDebugLog(@"[MUSIC] Presenting fallback YTMULyricsViewController bottom sheet");
    YTMULyricsViewController *lyricsVC = [[YTMULyricsViewController alloc] init];
    lyricsVC.isModal = YES;
    lyricsVC.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sheet = lyricsVC.sheetPresentationController;
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = NO;
    }
    NSString *tapVideoID = YTMUResolveVideoIDForOpen(resolvedVideoID);
    if (tapVideoID) {
        [lyricsVC fetchLyricsForVideo:tapVideoID];
    }
    [top presentViewController:lyricsVC animated:YES completion:^{
        if (!tapVideoID) {
            NSString *lateVideoID = YTMUResolveVideoIDForOpen(nil);
            if (lateVideoID) {
                [lyricsVC fetchLyricsForVideo:lateVideoID];
            } else {
                UILabel *statusLabel = [lyricsVC.tableView.tableHeaderView viewWithTag:8888];
                if (statusLabel) statusLabel.text = @"No video playing";
            }
        }
    }];
}

// Same-page merged lyrics: add YTMUMergedLyricsView directly to the
// watch host view -- the player's own hierarchy stays in place and
// cover + title + artist morph into the merged header while the
// backdrop crossfades. No child controller, no presentation. When the
// watch host cannot be resolved the view goes into the topmost
// controller's view instead (still a view on the same surface, just
// without native shared elements to fly from); it never degrades to
// a modal controller.
static void YTMUOpenMergedLyricsInPlayer(UIViewController *fromVC) {
    if (g_mergedLyricsView && g_mergedLyricsView.ytmu_isClosing)
        [g_mergedLyricsView ytmu_forceDetach];
    if (g_mergedLyricsView && g_mergedLyricsView.window &&
        !g_mergedLyricsView.ytmu_isClosing) {
        NSString *vid = YTMUResolveVideoIDForOpen(nil);
        if (vid) [g_mergedLyricsView ytmu_fetchLyricsForVideo:vid];
        return;
    }
    UIView *host = nil;
    @try {
        id parent = fromVC ? [fromVC valueForKey:@"parentViewController"] : nil;
        if (parent && [parent respondsToSelector:@selector(view)])
            host = [parent valueForKey:@"view"];
    } @catch (NSException *e) { host = nil; }
    if (!host || !host.window) {
        UIViewController *top = topMostViewController();
        if (top.isViewLoaded && top.view.window) host = top.view;
    }
    if (!host || !host.window) {
        UIWindow *win = [UIApplication sharedApplication].keyWindow;
        if (win) host = win;
    }
    NSString *vid = YTMUResolveVideoIDForOpen(nil);
    if (!host) {
        sendDebugLog(@"[WARN] merged lyrics: no host view at all, giving up");
        return;
    }
    // Rapid reopen during the close morph: close cleared the global,
    // so find the closing surface in the host and land it instantly
    // first. Otherwise the new surface records native chrome in its
    // mid-fade/hidden state and restores that wrong state on close,
    // and two merged pages overlap for the rest of the timeline.
    for (UIView *sub in [host.subviews copy]) {
        if ([sub isKindOfClass:[YTMUMergedLyricsView class]] &&
            ((YTMUMergedLyricsView *)sub).ytmu_isClosing)
            [(YTMUMergedLyricsView *)sub ytmu_forceDetach];
    }
    // Resolve the shared elements BEFORE our page enters the hierarchy:
    // the native cover and the title/artist labels under it. Searching
    // after adding the page could match our own backdrop image view
    // (full-bounds, >= 240 wide) as the "cover".
    UIView *artworkView = nil;
    CGRect coverFrame = CGRectZero;
    {
        // Score every candidate: the player cover is a large, visible,
        // near-square, unflipped image centred in the upper half. A
        // carousel neighbour is off-centre/scaled, a backdrop field is
        // full-bounds, a video thumb is 16:9 -- all score below it, and
        // a flipped/rotated view is rejected outright (its image alone
        // would fly mirrored/upside-down).
        CGFloat hostW = CGRectGetWidth(host.bounds);
        CGFloat hostH = CGRectGetHeight(host.bounds);
        CGFloat bestScore = -1;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:host];
        NSInteger visits = 0;
        while (stack.count && visits++ < 6000) {
            UIView *u = stack.lastObject; [stack removeLastObject];
            if (u.tag == 7317 || u.tag == 7319 || u.tag == 7331 ||
                u.tag == 7333 || u.tag == 9998) continue;
            if ([u isKindOfClass:UIImageView.class] &&
                ((UIImageView *)u).image && !u.hidden && u.alpha > 0.05) {
                CGRect r = [u convertRect:u.bounds toView:host];
                CGFloat w = CGRectGetWidth(r), h = CGRectGetHeight(r);
                CGAffineTransform t = u.transform;
                BOOL flipped = t.a < 0 || t.d < 0 ||
                               fabs(t.b) > 0.01 || fabs(t.c) > 0.01;
                CGRect visible = CGRectIntersection(r, host.bounds);
                if (!flipped && w >= 240 && w <= hostW * 0.95 &&
                    h >= 200 && h <= hostH * 0.62 &&
                    CGRectGetWidth(visible) >= w * 0.85 &&
                    CGRectGetHeight(visible) >= h * 0.85 &&
                    CGRectGetMidY(r) < hostH * 0.55) {
                    CGFloat aspect = h > 0 ? w / h : 0;
                    CGFloat squareBonus = 1.0 - MIN(1.0, fabs(aspect - 1.0));
                    CGFloat centreBonus = 1.0 - MIN(1.0,
                        fabs(CGRectGetMidX(r) - hostW / 2.0) / MAX(hostW, 1));
                    CGFloat score = w * (0.55 + 0.30 * squareBonus +
                                         0.15 * centreBonus);
                    if (score > bestScore) {
                        bestScore = score;
                        artworkView = u;
                        coverFrame = r;
                    }
                }
            }
            [stack addObjectsFromArray:u.subviews];
        }
    }
    UILabel *nativeTitle = nil, *nativeArtist = nil;
    NSArray<UILabel *> *titleCopies = nil;
    YTMUFindNativeTitleArtist(host, nil, coverFrame, &nativeTitle,
                              &nativeArtist, &titleCopies);
    UIImage *coverImage = nil;
    if ([artworkView isKindOfClass:UIImageView.class])
        coverImage = ((UIImageView *)artworkView).image;
    if (!coverImage) coverImage = YTMULGCurrentArtwork();

    YTMUMergedLyricsView *merged =
        [[YTMUMergedLyricsView alloc] initWithFrame:host.bounds];
    g_mergedLyricsView = merged;
    if (artworkView) {
        // The native cover joins title/artist in the hidden set the
        // morph restores on landing/close.
        YTMUMorphState(merged, YES)[@"nativeCoverView"] = artworkView;
    }
    [merged ytmu_openInHost:host
                 coverImage:coverImage
                 coverFrame:coverFrame
                nativeTitle:nativeTitle
               nativeArtist:nativeArtist
                titleCopies:titleCopies
                    videoID:vid];
}

void openLyricsFromViewController(UIViewController *parentVC) {
    sendDebugLog(@"[MUSIC] openLyricsFromViewController called");
    // Toggle: pressing lyrics while lyrics are already up closes them
    // (Apple Music behaviour). Re-entering the open path instead
    // collapsed the embedded panel and re-presented mid-collapse --
    // the corrupted half-sheet in the Build 517 screenshot (p4).
    {
        if (g_mergedLyricsView && g_mergedLyricsView.window &&
            !g_mergedLyricsView.ytmu_isClosing) {
            [g_mergedLyricsView ytmu_closeAnimated:YES];
            sendDebugLog(@"[MUSIC] openLyrics: merged lyrics view already up, toggled closed");
            return;
        }
        UIViewController *topNow = topMostViewController();
        YTMULyricsViewController *up = nil;
        if (topNow && [topNow isKindOfClass:[YTMULyricsViewController class]]) {
            up = (YTMULyricsViewController *)topNow;
        } else if (topNow && [topNow.presentedViewController isKindOfClass:[YTMULyricsViewController class]]) {
            up = (YTMULyricsViewController *)topNow.presentedViewController;
        }
        if (up) {
            [up dismissModal];
            sendDebugLog(@"[MUSIC] openLyrics: lyrics already up (modal), toggled closed");
            return;
        }
        if (isLyricsViewVisibleOnScreen()) {
            UIWindow *win = [UIApplication sharedApplication].keyWindow;
            UIView *embedded = win ? [win viewWithTag:9999] : nil;
            UIViewController *owner = embedded ? [embedded _viewControllerForAncestor] : nil;
            if ([owner isKindOfClass:[YTMULyricsViewController class]]) {
                [(YTMULyricsViewController *)owner dismissModal];
                sendDebugLog(@"[MUSIC] openLyrics: lyrics already up (embedded), toggled closed");
                return;
            }
        }
    }
    NSString *resolvedVideoID = YTMUResolveVideoIDForOpen(nil);
    if (!resolvedVideoID) {
        sendDebugLog(@"[WARN] openLyrics: no video ID could be resolved");
    }

    // Merged portrait (lyrics glass on): go straight to our fullscreen
    // modal page -- the embedded engagement panel is YT's sheet over the
    // player, so the original player stayed visible above/behind it
    // (Build 514 screenshot). The fallback presentation below already
    // presents FullScreen with the cover morph in exactly this mode.
    BOOL mergedPortraitOpen = !YTMUIsInterfaceLandscape() && YTMULGFeatureEnabled(@"lyricsV2Enabled");
    if (mergedPortraitOpen) {
        // Same page: host inside the watch view (no presentation), so
        // the transition is the reference in-place transform.
        sendDebugLog(@"[MUSIC] openLyrics: merged view in player surface, skipping native panel + modal");
        YTMUOpenMergedLyricsInPlayer(parentVC);
        return;
    } else if (g_activeEngagementPanelContainer) {
        NSArray *panelIDs = @[@"PAmusic_watch_lyrics_panel", @"music_watch_lyrics_panel", @"lyrics"];
        for (NSString *pid in panelIDs) {
            if ([g_activeEngagementPanelContainer respondsToSelector:@selector(showEngagementPanelWithIdentifier:animated:)]) {
                [g_activeEngagementPanelContainer performSelector:@selector(showEngagementPanelWithIdentifier:animated:) withObject:pid withObject:(id)kCFBooleanTrue];
            } else if ([g_activeEngagementPanelContainer respondsToSelector:@selector(showEngagementPanelWithIdentifier:)]) {
                [g_activeEngagementPanelContainer performSelector:@selector(showEngagementPanelWithIdentifier:) withObject:pid];
            } else if ([g_activeEngagementPanelContainer respondsToSelector:@selector(openEngagementPanelWithIdentifier:animated:)]) {
                [g_activeEngagementPanelContainer performSelector:@selector(openEngagementPanelWithIdentifier:animated:) withObject:pid withObject:(id)kCFBooleanTrue];
            } else {
                sendDebugLog(@"[WARN] engagement panel container responds to none of the known show/open selectors");
                break;
            }
        }
    } else {
        sendDebugLog(@"[WARN] openLyrics: no active engagement panel container captured, native panel path skipped entirely");
    }

    YTMUAttemptFallbackPresent(resolvedVideoID, 0, YTMUCurrentOrientationGeneration());
}

void openLyricsFullscreenForLandscape(void) {
    if (isLyricsViewVisibleOnScreen()) {
        sendDebugLog(@"[MUSIC] landscape open: lyrics already visible");
        return;
    }
    if (!YTMUIsInterfaceLandscape()) return;
    // Read at the present site too, not only where the chain is armed: this is
    // the last gate before a view controller exists, and the switch may have
    // been flipped while a chain was mid-flight.
    if (!YTMULandscapeAutoOpenEnabled()) {
        sendDebugLog(@"[MUSIC] landscape open suppressed: lyricsFullscreenAutoOpen is off");
        return;
    }

    UIViewController *top = topMostViewController();
    if (!top) return;
    if ([top isKindOfClass:[YTMULyricsViewController class]]) return;
    if ([top.presentedViewController isKindOfClass:[YTMULyricsViewController class]]) return;
    if (top.presentedViewController || top.isBeingPresented || top.isBeingDismissed) {
        sendDebugLog(@"[WARN] landscape open suppressed: top busy");
        return;
    }

    NSString *vid = YTMUResolveCurrentVideoID();
    if (!vid) {
        sendDebugLog(@"[WARN] landscape open: no video ID");
        return;
    }

    sendDebugLog(@"[MUSIC] landscape auto-presenting fullscreen lyrics");
    YTMULyricsViewController *lyricsVC = [[YTMULyricsViewController alloc] init];
    lyricsVC.isModal = YES;
    lyricsVC.modalPresentationStyle = UIModalPresentationFullScreen;
    lyricsVC.modalPresentationCapturesStatusBarAppearance = YES;
    [lyricsVC fetchLyricsForVideo:vid];
    [top presentViewController:lyricsVC animated:YES completion:nil];
}

// Bounded retry chain: a single deferred attempt misses whenever the
// interface hasn't finished rotating, the top VC is mid-presentation, or
// the video ID isn't resolved yet. Keep trying while the phone stays
// landscape; every attempt re-checks visibility first so we never double
// present.
//
// `generation` is the orientation decision that armed it. A newer decision --
// a rotate back to portrait, a close, the switch going off -- bumps the
// generation, and a stale chain stops instead of spending its remaining ~2.75s
// of retries looking for a chance to present.
static void YTMUAttemptLandscapeOpenChain(int left, NSUInteger generation) {
    if (left <= 0) return;
    if (generation != YTMUCurrentOrientationGeneration()) {
        sendDebugLog(@"[MUSIC] landscape open chain cancelled: superseded by a newer decision");
        return;
    }
    // Re-read per step: the switch can go off while the chain is in flight.
    if (!YTMULandscapeAutoOpenEnabled()) {
        sendDebugLog(@"[MUSIC] landscape open chain cancelled: lyricsFullscreenAutoOpen is off");
        return;
    }
    if (isLyricsViewVisibleOnScreen()) return;
    if (!YTMUIsInterfaceLandscape()) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            YTMUAttemptLandscapeOpenChain(left - 1, generation);
        });
        return;
    }
    NSString *vid = YTMUResolveCurrentVideoID();
    UIViewController *top = topMostViewController();
    if (!vid.length || !top || top.presentedViewController || top.isBeingPresented || top.isBeingDismissed) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            YTMUAttemptLandscapeOpenChain(left - 1, generation);
        });
        return;
    }
    openLyricsFullscreenForLandscape();
}

// The single arming point. The device notification PRECEDES the interface
// rotation, so the interface is only trusted after a deferral longer than a
// rotation animation: a face-up jitter in landscape must not arm a chain, and
// a rotate to portrait must not re-arm one for the landscape it just left.
static void YTMULandscapeArm(int budget) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!YTMULandscapeAutoOpenEnabled()) {
            sendDebugLog(@"[MUSIC] landscape open not armed: lyricsFullscreenAutoOpen is off");
            // A decision not to open still invalidates whatever a previous
            // orientation armed, so its chain cannot present behind the switch.
            YTMUBumpOrientationGeneration();
            return;
        }
        if (!YTMUIsInterfaceLandscape()) {
            sendDebugLog(@"[MUSIC] landscape open not armed: interface is portrait");
            YTMUBumpOrientationGeneration();
            return;
        }
        NSUInteger generation = YTMUBumpOrientationGeneration();
        YTMUAttemptLandscapeOpenChain(budget, generation);
    });
}

static void YTMULandscapeOrientationChanged(NSNotification *note) {
    UIDeviceOrientation o = [UIDevice currentDevice].orientation;
    BOOL deviceLandscape = (o == UIDeviceOrientationLandscapeLeft || o == UIDeviceOrientationLandscapeRight);
    if (!deviceLandscape) {
        // Missed earlier (flat rotation, late observer, already landscape on
        // entry): try anyway, but only once the interface has settled -- this
        // branch also catches the device going flat in an existing landscape,
        // where arming immediately used to re-arm on every jitter.
        YTMULandscapeArm(2);
        return;
    }
    YTMULandscapeArm(4);
}

void YTMURegisterLandscapeAutoOpen(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        [[UIDevice currentDevice] beginGeneratingDeviceOrientationNotifications];
        [[NSNotificationCenter defaultCenter] addObserverForName:UIDeviceOrientationDidChangeNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            YTMULandscapeOrientationChanged(note);
        }];
    });
}
