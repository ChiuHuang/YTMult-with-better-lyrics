#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import "YTMULiquidGlassPreferences.h"
#import "YTMUVisualStyle.h"

static NSString *const YTMUThemeChanged = @"YTMUThemeChanged";
static UIColor *YTMUPrimaryColor;
static UIColor *YTMUSecondaryColor;
static UIColor *YTMURawArtworkAverage;
static char kThemeGradientKey;
static const void *kThemeGradient = &kThemeGradientKey;
// Dedupe/throttle for the setImage: hook below. Both are written from whatever
// thread set the image and read only to decide whether to skip work, so a torn
// read can at worst publish once more or once less -- no invariant depends on
// them. The image is one retained artwork, not a cache.
static UIImage *YTMULastThemeImage;
static UIImage *YTMULastRequestedImage;
static CFTimeInterval YTMULastRequestedAt;
// The mini player uses a CROPPED thumbnail (mostly the blue dress); the full
// player's carousel shows the whole cover (gold frame included, warmer). Both
// setImage: calls reach the same publish path, so a late mini thumbnail used
// to repaint the full player with the crop's average. Rank the sources: a
// full-player page always outranks the mini thumbnail.
static NSInteger YTMULastRequestedRank = -1;
static NSInteger YTMUAppliedRank = -1;
static UIImage *YTMUAppliedImage;

extern "C" UIImage *YTMULGCurrentArtwork(void) { return YTMULastThemeImage; }
extern "C" UIColor *YTMULGCurrentArtworkMean(void) { return YTMURawArtworkAverage; }
// The CLEAN artwork colour: the same 1x1 sample YTMURawArtworkAverage holds,
// exposed under a name that says "use this as the song tint". Kept separate
// from YTMULGCurrentArtworkMean so every olive-blended reader is greppable --
// the point of this accessor is that its readers DON'T blend.
extern "C" UIColor *YTMULGArtworkTint(void) { return YTMURawArtworkAverage; }

// wholeAppSongThemeEnabled / playerSongThemeEnabled, both ANDed with the
// tweak master and the iOS 13 material gate by the shared helper.
static BOOL YTMUThemePref(NSString *key) {
    return YTMULGFeatureEnabled(key);
}
static CGFloat YTMUCarouselCellScore(UICollectionView *cv, UICollectionViewCell *cell) {
    CGRect r = [cv convertRect:cell.frame fromView:cell.superview ?: cv];
    return fabs(CGRectGetMidX(r) - CGRectGetMidX(cv.bounds)) / MAX(1.0, r.size.width)
         + fabs(CGRectGetMidY(r) - CGRectGetMidY(cv.bounds)) / MAX(1.0, r.size.height);
}
// The carousel publishes NEIGHBOUR pages too: every Up-next card is its own
// YTMPlayerCarouselCell, its artwork is a related video's MV still. When the
// player sheet is pulled down the viewport gets short, and a neighbour can
// pass a 50%-visible test while the real page no longer does -- the backdrop
// then wears the neighbour's palette. Pick the cell closest to the visible
// centre instead; only that one may publish, whatever the sheet height.
static BOOL YTMUCarouselPageCurrent(UIView *view) {
    UICollectionViewCell *cell = nil;
    UICollectionView *cv = nil;
    for (UIView *v = view; v; v = v.superview) {
        if (!cv && [v isKindOfClass:[UICollectionView class]]) cv = (UICollectionView *)v;
        if ([v isKindOfClass:[UICollectionViewCell class]]) { cell = (UICollectionViewCell *)v; break; }
    }
    if (!cell) return YES;
    if (!cv) return YES;
    if (CGRectIsEmpty(cell.frame) || cell.frame.size.width < 1.0) return YES;
    CGRect cellInCv = [cv convertRect:cell.frame fromView:cell.superview ?: cv];
    if (CGRectIsEmpty(CGRectIntersection(cellInCv, cv.bounds))) return NO;
    CGFloat score = YTMUCarouselCellScore(cv, cell);
    UICollectionViewCell *closest = cell;
    for (UICollectionViewCell *other in cv.visibleCells) {
        if (other == cell) continue;
        CGRect r = [cv convertRect:other.frame fromView:other.superview ?: cv];
        if (CGRectIsEmpty(CGRectIntersection(r, cv.bounds))) continue;
        CGFloat s = YTMUCarouselCellScore(cv, other);
        if (s < score) { score = s; closest = other; }
    }
    return closest == cell && score <= 0.75;
}
static BOOL YTMUCarouselPageJudged(UIView *view) {
    for (UIView *v = view; v; v = v.superview) {
        if ([v isKindOfClass:[UICollectionViewCell class]]) {
            UICollectionViewCell *cell = (UICollectionViewCell *)v;
            return !CGRectIsEmpty(cell.frame) && cell.frame.size.width >= 1.0;
        }
    }
    return YES; // no carousel cell (mini player) -- always judgeable
}
// 2 = full-player carousel page, 1 = mini thumbnail, -1 = not our artwork.
static NSInteger YTMUThemeSourceRank(UIView *view) {
    for (UIView *v = view; v; v = v.superview) {
        NSString *name = NSStringFromClass(v.class);
        if ([name isEqualToString:@"YTMPlayerCarouselCell"]) {
            return YTMUCarouselPageCurrent(view) ? 2 : -1;
        }
        if ([name isEqualToString:@"YTMMiniPlayerView"]) return 1;
    }
    return -1;
}
// A hidden or offscreen image view must never repaint the visible player.
static BOOL YTMUThemeViewVisible(UIView *view) {
    if (!view.window || view.hidden || view.alpha < 0.05) return NO;
    CGRect r = [view convertRect:view.bounds toView:nil];
    return !CGRectIsEmpty(r) && CGRectGetWidth(r) >= 0.5 && CGRectGetHeight(r) >= 0.5;
}
static UIColor *YTMUAverage(UIImage *image) {
    if (!image.CGImage) return nil;
    unsigned char pixel[4] = {0};
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixel, 1, 1, 8, 4, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!context) return nil;
    CGContextDrawImage(context, CGRectMake(0, 0, 1, 1), image.CGImage);
    CGContextRelease(context);
    return [UIColor colorWithRed:pixel[0]/255.0 green:pixel[1]/255.0 blue:pixel[2]/255.0 alpha:1.0];
}
static UIColor *YTMUColor(UIColor *color, CGFloat saturation, CGFloat brightness) {
    CGFloat h=0,s=0,b=0,a=0;
    if (![color getHue:&h saturation:&s brightness:&b alpha:&a]) return color;
    return [UIColor colorWithHue:h saturation:MIN(.82,MAX(.30,s+saturation)) brightness:MIN(.78,MAX(.20,b*brightness)) alpha:1];
}
static void YTMUPublishTheme(UIImage *image, NSInteger sourceRank) {
    if (sourceRank < 1) return;
    // 24pt, not 80: the mini player's thumbnail is a 40pt image (YT loads it at
    // screen scale, so UIImage.size is 40 points, not 120) and it is the ONLY
    // artwork on screen while the user browses the home tab. The old 80pt
    // floor threw it away, so YTMUPrimaryColor stayed nil everywhere except
    // the open full player -- which is exactly why the full player was tinted
    // and the whole app was not. The ancestor check below, not the size, is
    // what keeps this to real cover art.
    if (!image || image.size.width < 24 || image.size.height < 24) return;
    // This runs from a %hook on UIImageView -setImage:, so it is on the path of
    // EVERY image the app ever sets. Three reasons to bail before the bitmap
    // draw: both theme switches are off (the only reader, YTMUApplyTheme,
    // returns early without them); this exact artwork was just published (YT
    // re-sets the same thumbnail on every relayout); or a burst of images is
    // still in flight, in which case only the last one is worth sampling.
    if (!YTMUThemePref(@"wholeAppSongThemeEnabled") && !YTMUThemePref(@"playerSongThemeEnabled")) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (image == YTMULastRequestedImage && sourceRank <= YTMULastRequestedRank && now - YTMULastRequestedAt < 1.0) return;
    YTMULastRequestedImage = image; YTMULastRequestedAt = now; YTMULastRequestedRank = sourceRank;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        UIColor *average = YTMUAverage(image); if (!average) return;
        // No sage/olive blend on the artwork-derived pair any more: 22-30% of
        // those constants is the yellow cast a blue cover carried into the
        // whole player gradient. YTMUColor's own clamps (sat .30-.82,
        // brightness .20-.78) are the only shaping; a near-grey cover keeps
        // its grey because YTMUSongHue's .12 floor gates the CHROME helpers,
        // not this gradient.
        UIColor *primary = YTMUColor(average, .18, .90);
        UIColor *secondary = YTMUColor(average, .02, .48);
        dispatch_async(dispatch_get_main_queue(), ^{
            // A lower-ranked source (mini thumbnail) must never overwrite the
            // full player's cover, even when its conversion finishes later.
            // A new image pointer starts a fresh song's ranking.
            if (image != YTMUAppliedImage) {
                YTMUAppliedImage = image;
                YTMUAppliedRank = -1;
            }
            if (sourceRank < YTMUAppliedRank) return;
            YTMUAppliedRank = sourceRank;
            // YTMULGCurrentArtwork() feeds the blurred artwork backdrop.
            // Publishing it at REQUEST time let a lower-ranked thumbnail that
            // lost the palette race still replace the cover in that backdrop.
            YTMULastThemeImage = image;
            // Only announce an actual change: the notification has no observer
            // in the tweak today, and a repaint on an identical colour is pure
            // layout churn on a song change.
            YTMURawArtworkAverage = average;
            if ([YTMUPrimaryColor isEqual:primary]) return;
            YTMUPrimaryColor=primary; YTMUSecondaryColor=secondary;
            [[NSNotificationCenter defaultCenter] postNotificationName:YTMUThemeChanged object:nil]; });
    });
}
// The last host the player backdrop was painted on, and its VC, weakly:
// the whole-app hook below uses them to take the stack down if the player
// stopped being visible without a layout/disappear pass of its own (the
// minimize-to-mini path does not reliably deliver either).
static __weak UIView *YTMUPaintedHost;
static __weak UIViewController *YTMUPaintedNPVC;

static void YTMURemoveTheme(UIView *host) {
    if (!host) return;
    CAGradientLayer *gradient = objc_getAssociatedObject(host, kThemeGradient);
    if (gradient) {
        [gradient removeFromSuperlayer];
        objc_setAssociatedObject(host, kThemeGradient, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    YTMULGRemoveArtworkBackdrop(host);
    if (YTMUPaintedHost == host) { YTMUPaintedHost = nil; YTMUPaintedNPVC = nil; }
}

static void YTMUApplyTheme(UIView *host, BOOL wholeApp) {
    if (wholeApp) {
        // NEVER paint the opaque artwork stack on the browse/content host.
        // That was the all-tabs-blank bug: the stack sits in a shared
        // container, tab child views get inserted at index 0 UNDER it,
        // and the full-bleed artwork+blur+tint+wash then covers every
        // tab solid (mini player + tab bar, added later, stayed visible)
        // while eating touches. The whole-app song tint survives as the
        // translucent wash HomeLiquidGlassV2 paints INSIDE the browse
        // container, behind its scroll view. This hook is now cleanup:
        // strip any stack an earlier pass left on this host.
        YTMURemoveTheme(host);
        return;
    }
    if (!YTMUThemePref(@"playerSongThemeEnabled")) { YTMURemoveTheme(host); return; }
    CAGradientLayer *gradient = objc_getAssociatedObject(host,kThemeGradient);
    if (!gradient) { gradient=[CAGradientLayer layer]; [host.layer insertSublayer:gradient atIndex:0];
        objc_setAssociatedObject(host,kThemeGradient,gradient,OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    // Neutral dark when no artwork has been sampled yet. This used to be
    // (.16,.12,.22) -- a violet -- the one thing on this surface that can be
    // wrong for EVERY cover at once: it is what shows on the player between the
    // player opening and the thumbnail landing, so the whole screen washes
    // purple before it has any colour to match. Neutral reads as "no colour
    // yet" and is replaced a frame later by the real one.
    UIColor *p=YTMUPrimaryColor?:[UIColor colorWithWhite:.11 alpha:1];
    UIColor *s=YTMUSecondaryColor?:[UIColor colorWithWhite:.02 alpha:1];
    gradient.frame=host.bounds; gradient.startPoint=CGPointMake(.15,0); gradient.endPoint=CGPointMake(.85,1);
    if (YTMULightThemeActive()) {
        // System colors resolve to light/dark on the actual trait change;
        // our song-tinted stops below stay the choice for dark theme.
        gradient.colors=@[(id)[UIColor systemBackgroundColor].CGColor,
                          (id)[UIColor secondarySystemBackgroundColor].CGColor,
                          (id)[UIColor tertiarySystemBackgroundColor].CGColor];
        host.backgroundColor=[UIColor systemBackgroundColor];
    } else {
        gradient.colors=@[(id)[p colorWithAlphaComponent:(wholeApp?.52:.82)].CGColor,(id)[s colorWithAlphaComponent:.96].CGColor,(id)UIColor.blackColor.CGColor];
        host.backgroundColor=UIColor.blackColor;
    }
    gradient.locations=wholeApp?@[@0,@.46,@1]:@[@0,@.62,@1];
    CGFloat r = 0, g = 0, b = 0;
    [YTMURawArtworkAverage getRed:&r green:&g blue:&b alpha:NULL];
    BOOL light = YTMURawArtworkAverage && (0.299 * r + 0.587 * g + 0.114 * b) > .55;
    BOOL lt = YTMULightThemeActive();
    YTMULGApplyArtworkBackdrop(host, lt ? .12 : (light ? .22 : .40),
        (lt || light) ? UIBlurEffectStyleLight : UIBlurEffectStyleDark);
}

static void YTMUStyleLyricsEntries(UIView *root) {
    for (UIView *view in root.subviews) {
        BOOL marked = view.tag == 9777 || view.tag == 9778 || objc_getAssociatedObject(view, @selector(ytmu_isLyricsButton));
        if (marked && !view.hidden && !CGRectIsEmpty(view.bounds)) {
            // NEUTRAL, not song glass: the chips sit straight on the artwork
            // backdrop and a song-hued fill competed with the cover (the same
            // "glass colour is wrong" report). They must stay readable, so a
            // translucent black backs the white ink instead of the song hue.
            view.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:.42];
            view.layer.cornerRadius = MIN(18.0, CGRectGetHeight(view.bounds) * 0.5);
            view.layer.cornerCurve = kCACornerCurveContinuous;
            view.layer.borderWidth = 0.0;
        }
        YTMUStyleLyricsEntries(view);
    }
}

%hook UIImageView
- (void)setImage:(UIImage *)image {
    %orig;
    if (!image) return;
    NSInteger rank = YTMUThemeSourceRank(self);
    if (rank < 1) return;
    // A cell image set before layout (or before the view joins a window) used
    // to publish immediately. Defer one main-queue turn, then re-check
    // visibility and the page geometry -- never publish on "unknown".
    if (!YTMUThemeViewVisible(self) || !YTMUCarouselPageJudged(self)) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf || !YTMUThemeViewVisible(strongSelf)) return;
            NSInteger deferredRank = YTMUThemeSourceRank(strongSelf);
            if (deferredRank >= 1) YTMUPublishTheme(image, deferredRank);
        });
        return;
    }
    YTMUPublishTheme(image, rank);
}
%end
@interface YTMNowPlayingView:UIView@end
%hook YTMNowPlayingView
- (void)layoutSubviews { %orig; YTMUStyleLyricsEntries(self); }
%end
// The song tint is painted on the whole PLAYER, not on the metadata block.
// It used to go on YTMNowPlayingView, which is only the title/artist/chips
// strip, so it rendered as a hard-edged rectangle floating in the middle of a
// black screen with the transport row sitting on flat black below it. The
// colours and the three stops are unchanged -- only the host grew, so the same
// gradient now runs from behind the album art down past the transport
// controls.
//
// YTMNowPlayingView must therefore NOT be a theme host any more: its own
// opaque backgroundColor would cover the controller's gradient and put the
// rectangle straight back. Only the chip styling stays behind, on the same
// host it always had -- it must NOT move to the controller, because
// -ytmuPlaceLyricsBesideThreeDot sets that chip's cornerRadius to a full pill
// on every pass, and the two would start fighting over views that used to be
// out of each other's reach.
// Let the host backdrop show through the player's own containers: an
// opaque carousel/header background would re-draw the seam at its edge
// even with the backdrop full-bleed. Same exemptions as the V2 player's
// clearing pass (glyphs, labels, artwork, glass, scrubber subtree, and
// our own backdrop/field tags stay untouched).
static void YTMUClearPlayerHost(UIView *root, NSInteger depth) {
    if (!root || depth > 7) return;
    for (UIView *v in root.subviews) {
        NSString *n = NSStringFromClass(v.class);
        if ((v.tag >= 7318 && v.tag <= 7321) || v.tag == 8577) continue;
        if ([n hasPrefix:@"YTMGradientScrim"] || [n hasPrefix:@"YTPlayerView"] ||
            [n hasPrefix:@"MLHAMIO"] || [n hasPrefix:@"YTMVideoOverlay"] ||
            [n hasPrefix:@"MPV"] || [n hasPrefix:@"YTVolumeBar"] ||
            [n hasPrefix:@"YTVRCaptionOverlay"]) continue;
        if ([v isKindOfClass:[UIVisualEffectView class]]) continue;
        if ([n containsString:@"Slider"] || [n containsString:@"Scrubber"]) continue;
        BOOL artwork = [v isKindOfClass:[UIImageView class]] && ((UIImageView *)v).image;
        BOOL button = [v isKindOfClass:[UIButton class]] || [n containsString:@"Button"];
        if (!artwork && ![v isKindOfClass:[UILabel class]] && !button) {
            v.backgroundColor = UIColor.clearColor;
            v.opaque = NO;
        }
        YTMUClearPlayerHost(v, depth + 1);
    }
}
// Is this view actually on screen as a player surface right now? Layout
// alone is not evidence: NPVC lays out while minimized to the mini bar,
// parked offscreen, and under a hidden/transparent ancestor, and painting
// the opaque stack then leaves it covering browse (the watch host stays
// in the hierarchy above the tabs). Require a window, a visible ancestor
// chain, and a substantial on-screen rect.
static BOOL YTMUViewOnScreen(UIView *view, CGFloat minHeight) {
    if (!view || !view.window) return NO;
    for (UIView *v = view; v; v = v.superview) {
        if (v.hidden || v.alpha < 0.05) return NO;
    }
    CGRect r = [view convertRect:view.bounds toView:nil];
    CGRect hit = CGRectIntersection(r, view.window.bounds);
    return CGRectGetWidth(hit) >= 300.0 && CGRectGetHeight(hit) >= minHeight;
}
static UIView *YTMUPlayerHost(UIViewController *vc) {
    UIView *host = vc.view;
    @try {
        id parent = [vc valueForKey:@"parentViewController"];
        if (parent && [parent respondsToSelector:@selector(view)]) {
            UIView *pv = [parent valueForKey:@"view"];
            if ([pv isKindOfClass:[UIView class]] && CGRectGetWidth(pv.bounds) >= 300) host = pv;
        }
    } @catch (NSException *e) { host = vc.view; }
    return host;
}
@interface YTMNowPlayingViewController:UIViewController@end
%hook YTMNowPlayingViewController
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    // A modal over the player took the backdrop down in viewWillDisappear;
    // force a layout pass so it repaints on return even at unchanged bounds.
    [self.view setNeedsLayout];
}
- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    // Restore the host before the player surface goes away: the stack must
    // never outlive the player and cover the tabs underneath.
    YTMURemoveTheme(YTMUPaintedHost);
    YTMURemoveTheme(YTMUPlayerHost(self));
    YTMURemoveTheme(self.view);
}
- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    YTMURemoveTheme(YTMUPaintedHost);
    YTMURemoveTheme(self.view);
}
- (void)viewDidLayoutSubviews {
    %orig;
    if (CGRectGetWidth(self.view.bounds) < 300) return;
    // NPVC.view is only the bottom strip (title..transport); painting the
    // gradient/backdrop on it drew a hard-edged rectangle whose top edge
    // sat right at the title, with flat page colour above it. Paint the
    // parent watch view instead so one continuous backdrop runs behind
    // header, carousel and controls, and clear the strip's own fill so
    // it cannot cover the backdrop it now floats on. Falls back to
    // self.view when there is no usable parent (early layout).
    UIView *host = YTMUPlayerHost(self);
    // Only while the player is genuinely presented: the strip on screen
    // AND the host a full player surface (not shrunk to the mini rect or
    // parked). Otherwise take the stack down instead of painting it over
    // browse. During present/dismiss animations this flips as the surface
    // settles; layout runs throughout, so the final state is correct.
    if (!YTMUViewOnScreen(self.view, 80.0) ||
        (host != self.view && !YTMUViewOnScreen(host, 320.0))) {
        YTMURemoveTheme(host);
        if (YTMUPaintedHost && YTMUPaintedHost != host) YTMURemoveTheme(YTMUPaintedHost);
        return;
    }
    if (host != self.view) {
        self.view.backgroundColor = UIColor.clearColor;
        self.view.opaque = NO;
        YTMUClearPlayerHost(host, 0);
    }
    YTMUApplyTheme(host, NO);
    if (YTMUThemePref(@"playerSongThemeEnabled")) {
        YTMUPaintedHost = host;
        YTMUPaintedNPVC = self;
    }
}
%end
@interface YTMContentViewController:UIViewController@end
%hook YTMContentViewController
- (void)viewDidLayoutSubviews {
    %orig;
    // Cleanup only (see YTMUApplyTheme wholeApp): no opaque stack on the
    // browse host, ever.
    YTMUApplyTheme(self.view, YES);
    // Belt and braces for the minimize path: if the painted player is no
    // longer on screen but its stack is still up, take it down here --
    // this layout runs on tab switches even when NPVC gets no pass.
    if (YTMUPaintedHost && YTMUPaintedNPVC &&
        !YTMUViewOnScreen(YTMUPaintedNPVC.view, 80.0)) {
        YTMURemoveTheme(YTMUPaintedHost);
    }
}
%end
