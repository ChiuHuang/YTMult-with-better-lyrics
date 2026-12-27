#ifndef YTMUVisualStyle_h
#define YTMUVisualStyle_h

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#import "YTMULiquidGlassPreferences.h"

// Declared here instead of importing LyricsShared.h: that header declares
// @interface YTMULyricsViewController, which several TUs redeclare locally,
// and importing it from this widely-included header breaks them.
#ifdef __cplusplus
extern "C" {
#endif
BOOL YTMULightThemeActive(void);
#ifdef __cplusplus
}
#endif

// Shared visual tokens for the menu, player, and lyrics surfaces.
static inline UIColor *YTMULGSage(void) {
    return [UIColor colorWithRed:0.62 green:0.69 blue:0.53 alpha:1.0];
}
static inline UIColor *YTMULGOlive(void) {
    return [UIColor colorWithRed:0.16 green:0.20 blue:0.12 alpha:1.0];
}
// PAGE CANVAS, not glass: the fill the search/suggestion pages stand on.
// Near-black NEUTRAL on purpose -- the olive token below is the glass
// palette, and a whole page filled with it reads as green (that was the
// "search and home went green" report). Keep the hue out of full-bleed
// surfaces; the capsule/cards carry the green at partial alpha instead.
static inline UIColor *YTMUPageInk(void) {
    return [UIColor colorWithRed:0.055 green:0.055 blue:0.062 alpha:1.0];
}
static inline UIColor *YTMULGAccentRed(void) {
    return [UIColor colorWithRed:1.0 green:0.12 blue:0.20 alpha:1.0];
}
static inline UIColor *YTMULGGlassFill(void) {
    return [YTMULGOlive() colorWithAlphaComponent:0.24];
}
static inline UIColor *YTMULGGlassBorder(CGFloat alpha) {
    return [YTMULGSage() colorWithAlphaComponent:alpha];
}
static inline UIColor *YTMULGBlendColor(UIColor *base, UIColor *tint, CGFloat amount) {
    CGFloat br = 0, bg = 0, bb = 0, ba = 0, tr = 0, tg = 0, tb = 0;
    if (![base getRed:&br green:&bg blue:&bb alpha:&ba] ||
        ![tint getRed:&tr green:&tg blue:&tb alpha:NULL]) return base;
    CGFloat t = MIN(1.0, MAX(0.0, amount));
    return [UIColor colorWithRed:br * (1.0 - t) + tr * t
                           green:bg * (1.0 - t) + tg * t
                            blue:bb * (1.0 - t) + tb * t
                           alpha:ba];
}

// SONG-DERIVED GLASS. Every player-page chrome colour reads the artwork mean
// through YTMULGArtworkTint() and keeps the cover's HUE -- no sage, no olive.
// The old surfaces blended 22-36% toward the fixed sage/olive palette, which
// is a yellow cast no blue cover survives (the "why does a blue cover have
// yellow glass" report), and the play/selected controls were a constant red
// the song never asked for. Near-grey covers (saturation < .12) return the
// OLD neutral so nothing is invented: a grey pixel's hue is meaningless, and
// the old saturation floor would have turned Suki's grey-white red. No
// artwork sampled yet means the same neutral, so the pre-first-frame look is
// exactly what shipped before.
static inline BOOL YTMUSongHue(UIColor *mean, CGFloat *hOut, CGFloat *sOut, CGFloat *bOut) {
    if (!mean) return NO;
    CGFloat h = 0, s = 0, b = 0, a = 0;
    if (![mean getHue:&h saturation:&s brightness:&b alpha:&a]) return NO;
    if (s < .12) return NO;
    if (hOut) *hOut = h;
    if (sOut) *sOut = s;
    if (bOut) *bOut = b;
    return YES;
}
static inline UIColor *YTMUSongGlassFill(CGFloat alpha) {
    CGFloat h = 0, s = 0, b = 0;
    if (!YTMUSongHue(YTMULGArtworkTint(), &h, &s, &b)) return YTMULGGlassFill();
    // Glassy band: darker than the cover so the white ink above it keeps its
    // contrast, saturation capped well below neon.
    return [UIColor colorWithHue:h saturation:MIN(.58, MAX(.20, s * .85))
                       brightness:MIN(.60, MAX(.14, b * .75)) alpha:alpha];
}
static inline UIColor *YTMUSongGlassBorder(CGFloat alpha) {
    CGFloat h = 0, s = 0, b = 0;
    if (!YTMUSongHue(YTMULGArtworkTint(), &h, &s, &b)) return YTMULGGlassBorder(alpha);
    return [UIColor colorWithHue:h saturation:MIN(.62, MAX(.22, s * .90))
                       brightness:MIN(.70, MAX(.24, b * .95)) alpha:alpha];
}
static inline UIColor *YTMUSongAccent(CGFloat alpha) {
    CGFloat h = 0, s = 0, b = 0;
    // White, not red: "no song colour" is a neutral state, and the red
    // fallback was the one path a transport button could still wear the
    // old accent after everything else followed the song.
    if (!YTMUSongHue(YTMULGArtworkTint(), &h, &s, &b)) return [UIColor.whiteColor colorWithAlphaComponent:alpha];
    // Vivid: this is the play button / selected tab / transport glyph, the
    // one loud spot the old red owned. Lifted above the glass band instead
    // of pasted over it.
    return [UIColor colorWithHue:h saturation:MIN(.92, MAX(.55, s * 1.20))
                       brightness:MIN(.92, MAX(.42, b * 1.40)) alpha:alpha];
}
static inline UIColor *YTMULGLyricAccent(BOOL lightBackdrop) {
    // The word-by-word wipe is the SUNG text, so it reads as the brightest ink
    // on the panel. It is deliberately not the brand red: a red wipe turns a
    // normal lyric sheet into an error state and fights the artwork.
    return lightBackdrop ? [UIColor colorWithWhite:0.08 alpha:1.0]
                         : [UIColor colorWithRed:0.98 green:0.97 blue:0.94 alpha:1.0];
}

static inline UIImage *YTMULGDitherPattern(void) {
    static UIImage *pattern;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(8, 8), NO, 1.0);
        CGContextRef context = UIGraphicsGetCurrentContext();
        CGContextSetFillColorWithColor(context, [YTMULGSage() colorWithAlphaComponent:0.22].CGColor);
        CGContextFillRect(context, CGRectMake(0, 0, 1, 1));
        CGContextSetFillColorWithColor(context, [YTMULGAccentRed() colorWithAlphaComponent:0.16].CGColor);
        CGContextFillRect(context, CGRectMake(4, 4, 1, 1));
        pattern = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    });
    return pattern;
}

// A sparse dither layer keeps the background texture consistent without
// intercepting touches or covering the controls above it.
static inline void YTMULGApplyDither(UIView *host, UIView *backgroundView, CGFloat opacity) {
    if (!host) return;
    static char key;
    UIImageView *texture = objc_getAssociatedObject(host, &key);
    if (!texture) {
        texture = [[UIImageView alloc] initWithFrame:host.bounds];
        texture.tag = 7318;
        texture.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        texture.userInteractionEnabled = NO;
        texture.backgroundColor = [UIColor colorWithPatternImage:YTMULGDitherPattern()];
        objc_setAssociatedObject(host, &key, texture, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!CGRectEqualToRect(texture.frame, host.bounds))
        texture.frame = host.bounds;
    if (fabs(texture.alpha - opacity) > 0.001) texture.alpha = opacity;
    if (texture.superview != host) {
        if (backgroundView.superview == host) [host insertSubview:texture aboveSubview:backgroundView];
        else [host insertSubview:texture atIndex:0];
    } else if (backgroundView.superview == host) {
        // Only reorder when the order is actually WRONG. An insert is a
        // didChangeSubviewIndexPath + setNeedsLayout on the host; this helper
        // runs from layoutSubviews (the search box calls it every pass), so an
        // unconditional insert re-triggered layout every pass and made the
        // host churn against its own hook. "Wrong" is not just below the
        // background: if the host's real content was inserted at index 0
        // after us (container VCs do exactly that on tab switches), the
        // texture can end up ABOVE that content, so anything other than
        // directly-above-the-background gets put back -- once, then stable.
        NSUInteger ti = [host.subviews indexOfObject:texture];
        NSUInteger bi = [host.subviews indexOfObject:backgroundView];
        if (ti != NSNotFound && bi != NSNotFound && ti != bi + 1) {
            [host insertSubview:texture aboveSubview:backgroundView];
        }
    }
}

// Shared by apply/remove below: a function-local static in each would be
// two different keys and removal would never find the stack.
static inline const void *YTMULGBackdropKey(void) {
    static char key;
    return &key;
}

static inline void YTMULGApplyArtworkBackdrop(UIView *host, CGFloat overlayAlpha, UIBlurEffectStyle blurStyle) {
    if (!host) return;
    const void *key = YTMULGBackdropKey();
    NSMutableDictionary *views = objc_getAssociatedObject(host, key);
    if (!views) {
        UIImageView *artwork = [[UIImageView alloc] initWithFrame:host.bounds];
        artwork.tag = 7319;
        // NEVER intercept touches: this is a full-bleed image view, and
        // UIImageView defaults to userInteractionEnabled=YES. When the
        // stack ended up above browse content (child views inserted at
        // index 0 under it), it ate every touch app-wide -- tabs blank,
        // search keyboard up but typing dead. Blur/tint/wash already opt
        // out; the artwork was the one that didn't.
        artwork.userInteractionEnabled = NO;
        artwork.contentMode = UIViewContentModeScaleAspectFill;
        artwork.clipsToBounds = YES;
        artwork.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
        blur.userInteractionEnabled = NO;
        blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        UIView *tint = [[UIView alloc] initWithFrame:host.bounds];
        tint.tag = 7320;
        tint.userInteractionEnabled = NO;
        tint.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        UIView *wash = [[UIView alloc] initWithFrame:host.bounds];
        wash.tag = 7321;
        wash.userInteractionEnabled = NO;
        wash.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        views = [@{@"artwork": artwork, @"blur": blur, @"tint": tint, @"wash": wash, @"blurStyle": @(blurStyle)} mutableCopy];
        objc_setAssociatedObject(host, key, views, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    UIImageView *artwork = views[@"artwork"];
    UIVisualEffectView *blur = views[@"blur"];
    UIView *tint = views[@"tint"];
    UIView *wash = views[@"wash"];
    UIImage *image = YTMULGCurrentArtwork();
    UIColor *mean = YTMULGCurrentArtworkMean();
    // Value-changed only, every write: this runs from NPVC's
    // viewDidLayoutSubviews, and same-value frame/image/alpha writes
    // plus unconditional sendSubviewToBack dirty-mark the host and
    // re-enter layout -- and the reorder fought FullPlayer's artwork
    // field (also sendSubviewToBack every pass), so the two backdrop
    // stacks swapped z-order on alternate passes and the background
    // visibly flashed between their composites during the morph.
    if (!CGRectEqualToRect(artwork.frame, host.bounds))
        artwork.frame = host.bounds;
    if (artwork.image != image) artwork.image = image;
    if (artwork.hidden != (image == nil)) artwork.hidden = image == nil;
    if (!CGRectEqualToRect(blur.frame, host.bounds)) blur.frame = host.bounds;
    CGFloat blurAlpha = image ? .82 : 0.0;
    if (fabs(blur.alpha - blurAlpha) > 0.001) blur.alpha = blurAlpha;
    NSNumber *previousStyle = views[@"blurStyle"];
    if (previousStyle.integerValue != blurStyle) {
        blur.effect = [UIBlurEffect effectWithStyle:blurStyle];
        views[@"blurStyle"] = @(blurStyle);
    }
    if (!CGRectEqualToRect(tint.frame, host.bounds)) tint.frame = host.bounds;
    // Both layers used to blend the sampled colour 28-36% toward olive --
    // dark yellow-green -- which is how a blue cover's background acquired a
    // yellow cast. The tint IS the song colour now (the blur already holds
    // the artwork, so the tint only has to push its hue one step closer), and
    // the wash is plain black: its job is contrast, not colour.
    UIColor *tintColor = mean ? [mean colorWithAlphaComponent:.34]
                              : UIColor.clearColor;
    if (![tint.backgroundColor isEqual:tintColor])
        tint.backgroundColor = tintColor;
    if (!CGRectEqualToRect(wash.frame, host.bounds)) wash.frame = host.bounds;
    UIColor *washColor = [(YTMULightThemeActive() ? UIColor.whiteColor
                                                  : UIColor.blackColor)
        colorWithAlphaComponent:overlayAlpha];
    if (![wash.backgroundColor isEqual:washColor])
        wash.backgroundColor = washColor;
    if (artwork.userInteractionEnabled) artwork.userInteractionEnabled = NO;
    if (blur.userInteractionEnabled) blur.userInteractionEnabled = NO;
    if (tint.userInteractionEnabled) tint.userInteractionEnabled = NO;
    if (wash.userInteractionEnabled) wash.userInteractionEnabled = NO;
    // Backmost, but reorder ONLY when the stack is actually wrong:
    // missing from the host, out of relative order, or buried above
    // real content (index > 4 leaves room for FullPlayer's field at
    // index 0 -- one fixed order, field then this stack, so neither
    // owner ever has to move the other's views again). A container
    // that later inserts real content at index 0 pushes the stack to
    // indices 1-4/2-5; the >4 test catches the second insertion.
    NSArray<UIView *> *stack = @[artwork, blur, tint, wash];
    BOOL orderOK = YES;
    NSUInteger prev = 0;
    for (NSUInteger i = 0; i < stack.count; i++) {
        UIView *layer = stack[i];
        if (layer.superview != host) { orderOK = NO; break; }
        NSUInteger idx = [host.subviews indexOfObject:layer];
        if (idx == NSNotFound || (i > 0 && idx <= prev)) {
            orderOK = NO; break;
        }
        prev = idx;
    }
    if (orderOK && prev > 4) orderOK = NO;
    if (!orderOK) {
        for (UIView *layer in @[wash, tint, blur, artwork]) {
            if (layer.superview != host)
                [host insertSubview:layer atIndex:0];
            else
                [host sendSubviewToBack:layer];
        }
    }
    UIColor *hostColor = YTMULightThemeActive()
        ? UIColor.systemBackgroundColor : UIColor.blackColor;
    if (![host.backgroundColor isEqual:hostColor])
        host.backgroundColor = hostColor;
    YTMULGApplyDither(host, wash, .48);
}

// Take the backdrop stack back out of a host (player minimized/dismissed,
// theme toggled off, or a host that must never carry it). Without this the
// opaque stack outlives the player surface it was painted for and covers
// whatever the host shows next. Direct subviews only for the dither
// (tag 7318): nested views elsewhere reuse backdrop tags (the player
// field's image is 7319) and must not be touched.
static inline void YTMULGRemoveArtworkBackdrop(UIView *host) {
    if (!host) return;
    const void *key = YTMULGBackdropKey();
    NSMutableDictionary *views = objc_getAssociatedObject(host, key);
    if (views) {
        for (NSString *name in @[@"artwork", @"blur", @"tint", @"wash"]) {
            UIView *layer = views[name];
            if (layer.superview == host) [layer removeFromSuperview];
        }
        objc_setAssociatedObject(host, key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (UIView *sub in [host.subviews copy]) {
        if (sub.tag == 7318) [sub removeFromSuperview];
    }
    if (host.backgroundColor != UIColor.clearColor)
        host.backgroundColor = UIColor.clearColor;
    if (host.opaque) host.opaque = NO;
}

#endif
