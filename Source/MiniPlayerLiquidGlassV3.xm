#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import "YTMULiquidGlassPreferences.h"
#import "YTMUVisualStyle.h"
// V2 master key, deliberately NOT V1's `liquidGlassEnabled`; V1's mini-player
// hook stands down while this is on (YTMULGV1Allowed in
// Source/YTMULiquidGlassPreferences.h).
static BOOL YTMUMiniEnabled(void){return YTMULGFeatureEnabled(@"liquidGlassV2Enabled");}
static char kMiniGlassKey;
static char kMiniMovedKey;
static char kMiniArtKey;
static char kMiniTopHiddenKey;
static char kMiniRelayoutKey;

static UIVisualEffectView *YTMUMiniGlass(UIView *host) {
    UIVisualEffectView *glass = objc_getAssociatedObject(host, &kMiniGlassKey);
    if (!glass) {
        glass = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
        glass.userInteractionEnabled = NO;
        glass.layer.cornerRadius = 18;
        glass.layer.cornerCurve = kCACornerCurveContinuous;
        glass.layer.borderWidth = .75;
        glass.clipsToBounds = YES;
        [host insertSubview:glass atIndex:0];
        objc_setAssociatedObject(host, &kMiniGlassKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    CGRect glassFrame = CGRectInset(host.bounds, 8, 4);
    if (!CGRectEqualToRect(glass.frame, glassFrame)) glass.frame = glassFrame;
    // NEUTRAL GLASS NOW: the song-derived fill was the third colour pass and
    // still never matched the big player's artwork backdrop (the "color is
    // still wrong" report), so the fill is gone and the blur carries the
    // surface. Border is the same white the artwork ring uses; the dither
    // detail below survives.
    if (glass.contentView.backgroundColor != UIColor.clearColor)
        glass.contentView.backgroundColor = UIColor.clearColor;
    // Mint accent (Vitrine's green): the bar border carries the song hue
    // at low alpha instead of plain white, so the mini bar reads as part
    // of the song theme without tinting the whole surface.
    UIColor *accent = YTMULGCurrentArtwork() ? YTMULGArtworkTint() : nil;
    CGColorRef border = accent ? [accent colorWithAlphaComponent:.45].CGColor
                               : [UIColor colorWithWhite:1.0 alpha:0.26].CGColor;
    if (!glass.layer.borderColor ||
        !CGColorEqualToColor(glass.layer.borderColor, border))
        glass.layer.borderColor = border;
    if(host.subviews.firstObject!=glass)[host sendSubviewToBack:glass];
    YTMULGApplyDither(host, glass, .48);
    return glass;
}

static UIImageView *YTMULoadedImage(UIView *root){NSMutableArray*q=[NSMutableArray arrayWithObject:root];while(q.count){UIView*v=q.firstObject;[q removeObjectAtIndex:0];[q addObjectsFromArray:v.subviews];if([v isKindOfClass:UIImageView.class]&&((UIImageView*)v).image)return(UIImageView*)v;}return nil;}
// The swipe carousel (art + title pages, the left ~332pt of the bar) paints an
// OPAQUE background of its own, and a bar-wide glass dish sent to the back of
// YTMMiniPlayerView is covered across all of it -- which is how the glass
// survived ONLY around the right-side buttons (the "trimmed out, only the
// icons kept" screenshot). Clear the collection/scroll surfaces the same way
// the V1 cleaner did, so the dish reads across the whole bar.
static void YTMUMiniClearBg(UIView *root){Class swipe=NSClassFromString(@"YTLightweightSwipeContentScrollView");for(UIView*v in root.subviews){if([v isKindOfClass:UICollectionView.class]||(swipe&&[v isKindOfClass:swipe])){v.backgroundColor=UIColor.clearColor;v.opaque=NO;}YTMUMiniClearBg(v);}}
// The mini player shares the glass surface and dither detail used by the
// pivot bar and full player, tinted by the SONG via YTMUSongGlassFill/Border
// (the artwork it displays is itself a theme publisher through
// DynamicArtworkThemeV2's mini-player path, and the song helpers fall back to
// the olive constants before the first sample). The thumbnail radius is the
// EFFECTIVE radius (radius/scale compensates the transform squash); 10pt on a
// 40pt tile was 25% -> "curved a lil too much", 7pt (17.5%) keeps the
// squircle shape at a level that does not read as a coin.
//
// THE "QUERCLE" FIX (the cover report: a CIRCLE that rotates over a static
// BLACK SQUARE = a half-square/half-circle blob). The spinner is not ours --
// nothing in this tweak rotates an image -- it is YT 9.35's mini art. Both
// parts go here, inside the pass that owns the bar's tree:
//   rotation: no animation stays on the art layer; the paint is the same
//             plain rounded RECT every pass re-asserts;
//   base:     the near-square black container under the art (<= 72pt wide)
//             matches the tile's radius and drops its fill, so the cover
//             reads as ONE rounded rect on the glass dish.
static void YTMUClearMountBg(UIView *v){if(![v isKindOfClass:UIImageView.class]){v.backgroundColor=UIColor.clearColor;v.layer.backgroundColor=UIColor.clearColor.CGColor;}for(UIView*s in v.subviews)YTMUClearMountBg(s);}
static void YTMUMiniTree(UIView *root){
    Class image=NSClassFromString(@"YTImageView");
    for(UIView*v in root.subviews){
        if(image&&[v isKindOfClass:image]){
            CGFloat w=CGRectGetWidth(v.bounds),h=CGRectGetHeight(v.bounds);
            if(w>=28&&w<=72&&h>=18&&h<=72){
                UIImageView*loaded=YTMULoadedImage(v);
                if(loaded){
                    UIImage *prevArt=objc_getAssociatedObject(v,&kMiniArtKey);
                    if(prevArt!=loaded.image){
                        objc_setAssociatedObject(v,&kMiniArtKey,loaded.image,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        if(v.layer.animationKeys.count){
                            for(NSString *key in [v.layer.animationKeys copy]){[v.layer removeAnimationForKey:key];}
                        }
                        for(UIView*base=v.superview;base&&base!=root;base=base.superview){
                            if(base.layer.animationKeys.count){
                                for(NSString *key in [base.layer.animationKeys copy]){[base.layer removeAnimationForKey:key];}
                            }
                        }
                    }
                    if(v.hidden)v.hidden=NO;if(v.alpha!=1)v.alpha=1;
                    if(loaded.hidden)loaded.hidden=NO;if(loaded.alpha!=1)loaded.alpha=1;
                    // Shape from the dump (15-43-36:379): the mount is
                    // 48x27 landscape holding a 27pt-tall square cover.
                    // The weird shape was radius math on the wrong box:
                    // landscape got radius h/2 (a pill) over a squircle
                    // base walk, so the cover read as a disc on a square.
                    // Correct shape: crop the mount's content to the
                    // centered square (side = h), radius 7 on that square,
                    // and clear the mount's own fill -- one rounded square.
                    BOOL square=(w/MAX(1.,h)>=0.8&&w/MAX(1.,h)<=1.25);
                    if (square) {
                        CGFloat scale=MIN(1,40.0/MAX(1,w));
                        v.transform=CGAffineTransformMakeScale(scale,scale);
                        v.layer.cornerRadius=7.0/scale;
                        // The LOADED image carries YT's own circular crop
                        // (radius = half its width); reshaping only the
                        // mount left the cover itself a disc cutting the
                        // artwork. Rounded square on the image too, radius
                        // compensated for the mount scale like the mount's.
                        loaded.contentMode=UIViewContentModeScaleAspectFill;
                        loaded.clipsToBounds=YES;
                        loaded.layer.cornerRadius=7.0/scale;
                        loaded.layer.cornerCurve=kCACornerCurveContinuous;
                        loaded.layer.masksToBounds=YES;
                        // Frame in superview coordinates in both
                        // cases: leaving a non-child loaded view at
                        // YT's frame kept its circular crop silhouette
                        // (the disc thumb on home).
                        CGRect lf=(loaded.superview==v)?v.bounds
                            :[v convertRect:v.bounds toView:loaded.superview];
                        if(!CGRectEqualToRect(loaded.frame,lf))loaded.frame=lf;
                    } else {
                        // The mount itself IS the clip (dump: 48x27 at
                        // 16,18.5 inside the 64pt bar, its loaded image
                        // fills the whole landscape box). Reshaping the
                        // child cannot change the silhouette: square the
                        // MOUNT instead -- height grows to the cover side
                        // (36pt), centered vertically in the bar, radius 7,
                        // and let the loaded image ScaleAspectFill it.
                        CGFloat side=36.0;
                        v.transform=CGAffineTransformIdentity;
                        CGFloat barH=CGRectGetHeight(root.bounds);
                        CGRect mf=v.frame;
                        mf.size=CGSizeMake(side,side);
                        mf.origin.x=16.0;
                        mf.origin.y=barH>0?(barH-side)/2.0:CGRectGetMinY(mf);
                        if(!CGRectEqualToRect(v.frame,mf))v.frame=mf;
                        v.layer.cornerRadius=7.0;
                        v.layer.cornerCurve=kCACornerCurveContinuous;
                        v.layer.masksToBounds=YES;
                        loaded.contentMode=UIViewContentModeScaleAspectFill;
                        loaded.clipsToBounds=YES;
                        // Frame in the LOADED view's superview coordinates:
                        // v.bounds is only correct when it is a direct
                        // child; the old code assigned bounds first and
                        // then converted that wrong rect.
                        CGRect lf2=(loaded.superview==v)?v.bounds
                            :[v convertRect:v.bounds toView:loaded.superview];
                        if(!CGRectEqualToRect(loaded.frame,lf2))loaded.frame=lf2;
                        loaded.layer.cornerRadius=7.0;
                        loaded.layer.cornerCurve=kCACornerCurveContinuous;
                        loaded.layer.masksToBounds=YES;
                    }
                    v.layer.cornerCurve=kCACornerCurveContinuous;
                    v.layer.masksToBounds=YES;
                    v.backgroundColor=UIColor.clearColor;v.layer.backgroundColor=UIColor.clearColor.CGColor;
                    for(UIView*m in v.subviews)YTMUClearMountBg(m);
                    // Spinner kills happen only on cover change (above):
                    // stripping animations every layout pass also stripped
                    // YT's own crossfade, so the cover blanked between passes.
                    // The base under the art goes with it, and this walk is
                    // the part Build 349 got wrong in two ways -- both now
                    // fixed:
                    //   - the stop was "width > 72pt", so a 76pt mount (and
                    //     anything larger) escaped with its fill intact and
                    //     the cover read as a CIRCLE riding a SQUARE ("squircle").
                    //     Size is the test now (the mount is a 48x27
                    //     landscape rect in some builds, so a shape test
                    //     walked off it entirely): ancestors up to 200pt
                    //     are mount chain, while the swipe PAGE (~332pt
                    //     wide) and the bar end the walk.
                    //   - the radius was 7/scale (11.2pt on a 64pt tile) while
                    //     the art's VISIBLE radius is 7pt, so the two edges
                    //     disagreed and the bigger one won at the corners.
                    //     Ancestors are not scaled, so they take a flat 7pt.
                    for(UIView*base=v.superview;base&&base!=root;base=base.superview){
                        CGFloat bw=CGRectGetWidth(base.bounds),bh=CGRectGetHeight(base.bounds);
                        if(bw<20.0||bh<20.0||bw>200.0||bh>200.0)break;
                        base.layer.cornerRadius=7.0;
                        base.layer.cornerCurve=kCACornerCurveContinuous;
                        base.backgroundColor=UIColor.clearColor;
                    }
                }
            }
        }
        YTMUMiniTree(v);
    }
}
// The mini bar's progress line: 1pt and all-but-invisible (a review said
// "no progress bar"). Raise it to 2pt and STOP -- the song accent here was
// reviewed as unwanted ("don't make the mini player's bar change color"), so
// the color paints belong to YT alone. The full player's scrubber hook skips
// scrubbers inside YTMMiniPlayerView, so nothing else recolors these fills.
static void YTMUMiniScrubber(UIView *host) {
    Class scrub = NSClassFromString(@"YTMStoryboardScrubber");
    if (!scrub) return;
    for (UIView *v in host.subviews) {
        if (![v isKindOfClass:scrub]) continue;
        if (CGRectGetWidth(v.bounds) < 100.0) continue;
        // Bottom edge of the bar, 2pt tall; only the GEOMETRY, never the fill.
        CGRect f = v.frame;
        CGRect nf = CGRectMake(CGRectGetMinX(f), CGRectGetHeight(host.bounds) - 2.0, CGRectGetWidth(f), 2.0);
        if (!CGRectEqualToRect(f, nf)) v.frame = nf;
    }
}

// YT parks the mini container at the top of the window (y 0 in the sheet,
// y 47 in video mode) while the full player is open, alpha still 1 -- the
// bar then overlaps the status bar / header. Docked home it sits at the
// bottom (y ~780). Hide it only in the top strip, restore on return.
static BOOL YTMUMiniAtTop(UIView *v){if(!v.window)return NO;return CGRectGetMinY([v convertRect:v.bounds toView:nil])<120.0;}
static void YTMUMiniTopVisibility(UIView *v){
    if(!v.window)return;
    if(YTMUMiniAtTop(v)){objc_setAssociatedObject(v,&kMiniTopHiddenKey,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);v.alpha=0;}
    else if([objc_getAssociatedObject(v,&kMiniTopHiddenKey)boolValue]){objc_setAssociatedObject(v,&kMiniTopHiddenKey,@NO,OBJC_ASSOCIATION_RETAIN_NONATOMIC);v.alpha=1;}
}

@interface YTMMiniPlayerView:UIView@end
static void YTMUMiniClampLabels(UIView *host){
    // Title/artist labels: cap the width before the cast/pause buttons so a
    // long Japanese title truncates inside the bar instead of running under
    // the controls (Build 503 screenshot), AND fit the stack vertically
    // inside the bar: the artist line sat below the bar's bottom edge,
    // where the tab bar (above the mini bar in z) clipped it. The bar does
    // not clip (clipsToBounds=NO for the shadow), so nothing else stopped
    // the label drawing into the tab bar's rect.
    CGFloat limit = CGRectGetWidth(host.bounds) - 120;
    if (limit < 100) return;
    NSMutableArray<UILabel *> *labels = [NSMutableArray array];
    NSMutableArray *stack = [NSMutableArray arrayWithObject:host];
    while (stack.count) {
        UIView *u = stack.lastObject;
        [stack removeLastObject];
        if ([u isKindOfClass:[UILabel class]]) {
            UILabel *l = (UILabel *)u;
            // Wide text labels only: transport glyphs/button labels keep
            // YT's geometry.
            BOOL inControl = NO;
            for (UIView *a = l.superview; a && a != host; a = a.superview) {
                if ([a isKindOfClass:[UIControl class]]) { inControl = YES; break; }
            }
            // Width >= 20, not 60: the artist label ("chiyo") is
            // narrower than 60pt and was excluded from the vertical
            // clamp, so it alone ran under the bar's bottom edge and
            // was clipped by the tab bar on home.
            if (!inControl && l.text.length && CGRectGetWidth(l.bounds) >= 20.0 &&
                l.font.pointSize >= 11.0) {
                [labels addObject:l];
                // Frame is in superview coordinates; measure in host
                // coordinates (labels nest inside the swipe pages).
                CGRect inHost = [l convertRect:l.bounds toView:host];
                if (CGRectGetMaxX(inHost) > limit) {
                    CGFloat shrink = CGRectGetMaxX(inHost) - limit;
                    l.frame = CGRectMake(CGRectGetMinX(l.frame), CGRectGetMinY(l.frame),
                                         MAX(40.0, CGRectGetWidth(l.frame) - shrink),
                                         CGRectGetHeight(l.frame));
                    l.lineBreakMode = NSLineBreakByTruncatingTail;
                }
            }
        }
        [stack addObjectsFromArray:u.subviews];
    }
    if (!labels.count) return;
    // Duplicate guard (2027-01-03 video): marquee hosts can carry two
    // copies of the same title label stacked with a small offset; the
    // full-player fix hid its duplicate, the mini bar never got one.
    // Same text + overlapping rect in host coordinates = second copy:
    // hidden AND alpha 0 (host unhides on marquee restart).
    for (NSUInteger i = 0; i < labels.count; i++) {
        UILabel *a = labels[i];
        if (a.hidden || a.alpha == 0) continue;
        CGRect ra = [a convertRect:a.bounds toView:host];
        for (NSUInteger j = i + 1; j < labels.count; j++) {
            UILabel *b = labels[j];
            if (![a.text isEqualToString:b.text]) continue;
            CGRect rb = [b convertRect:b.bounds toView:host];
            if (CGRectIntersectsRect(CGRectInset(ra, -4, -4), rb)) {
                if (!b.hidden) b.hidden = YES;
                if (b.alpha != 0) b.alpha = 0;
            }
        }
    }
    NSMutableArray<UILabel *> *visible = [NSMutableArray array];
    for (UILabel *l in labels) if (!l.hidden && l.alpha > 0) [visible addObject:l];
    if (!visible.count) return;
    // Glass dish is inset 4pt, scrubber takes the bottom 2pt: keep text
    // inside [6, height-8]. Center the whole stack in that band instead
    // of shifting up by a capped amount then shrinking label heights:
    // the cap (minY-topLimit) left the artist line below the dish and
    // the height shrink clipped its glyphs in half (2027-01-03 video,
    // 盧廣仲 cut by the tab bar). Label heights are never touched.
    CGFloat topLimit = 6.0;
    CGFloat bottomLimit = CGRectGetHeight(host.bounds) - 8.0;
    if (bottomLimit <= topLimit) return;
    CGFloat minY = CGFLOAT_MAX, maxY = 0;
    for (UILabel *l in visible) {
        CGRect inHost = [l convertRect:l.bounds toView:host];
        minY = MIN(minY, CGRectGetMinY(inHost));
        maxY = MAX(maxY, CGRectGetMaxY(inHost));
    }
    CGFloat stackH = maxY - minY;
    CGFloat bandH = bottomLimit - topLimit;
    // Anchor, do not recenter a stack that already fits: centering on
    // every pass made the title visibly drop whenever the visible-label
    // set changed (artist label arriving late shrank the measured stack
    // and the recenter pushed the title down). Only move when the stack
    // actually leaves the band, and then only enough to bring it back.
    CGFloat shift = 0;
    if (minY < topLimit) shift = topLimit - minY;
    else if (maxY > bottomLimit)
        shift = MAX(topLimit - minY, bottomLimit - maxY);
    (void)stackH; (void)bandH;
    if (fabs(shift) > 0.5) {
        for (UILabel *l in visible) {
            // Convert host-space shift into the label's superview space
            // (swipe pages may be scaled); 1:1 in practice, but do not
            // assume it.
            UIView *sup = l.superview;
            CGFloat supShift = shift;
            if (sup && sup != host) {
                CGPoint p0 = [host convertPoint:CGPointZero toView:sup];
                CGPoint p1 = [host convertPoint:CGPointMake(0, shift) toView:sup];
                supShift = p1.y - p0.y;
            }
            CGRect f = l.frame;
            f.origin.y += supShift;
            if (!CGRectEqualToRect(f, l.frame)) l.frame = f;
        }
    }
}
%hook YTMMiniPlayerView
- (void)didMoveToWindow{%orig;if(!self.window)objc_setAssociatedObject(self,&kMiniMovedKey,@NO,OBJC_ASSOCIATION_RETAIN_NONATOMIC);if(!YTMUMiniEnabled())return;self.clipsToBounds=NO;(void)YTMUMiniGlass(self);self.layer.shadowColor=UIColor.blackColor.CGColor;self.layer.shadowOpacity=.25;self.layer.shadowRadius=13;self.layer.shadowOffset=CGSizeMake(0,6);YTMUMiniTopVisibility(self);}
- (void)layoutSubviews{
    %orig;if(!YTMUMiniEnabled())return;self.clipsToBounds=NO;(void)YTMUMiniGlass(self);YTMUMiniClearBg(self);YTMUMiniTree(self);YTMUMiniScrubber(self);YTMUMiniClampLabels(self);YTMUMiniTopVisibility(self);
    // One deferred re-assert at a time: scheduling this on EVERY
    // layout pass stacked dozens of late mutation blocks that kept
    // rewriting frames/alpha after the bar had settled (jump/flash
    // on home after the exit morph).
    if(![objc_getAssociatedObject(self,&kMiniRelayoutKey)boolValue]){
        objc_setAssociatedObject(self,&kMiniRelayoutKey,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(.35*NSEC_PER_SEC)),dispatch_get_main_queue(),^{objc_setAssociatedObject(self,&kMiniRelayoutKey,@NO,OBJC_ASSOCIATION_RETAIN_NONATOMIC);if(!self.window)return;YTMUMiniClearBg(self);YTMUMiniTree(self);YTMUMiniScrubber(self);YTMUMiniClampLabels(self);});
    }
    // Fold/fade-back morph: the bar rises from ~12% smaller and half alpha
    // when it returns to the window (mini player reappearing after the full
    // player dismissed, or first launch). One shot per window entry; the
    // cover transform the tree owns is untouched here because the morph
    // runs on the bar itself.
    if(UIAccessibilityIsReduceMotionEnabled())return;
    if(self.window&&!YTMUMiniAtTop(self)&&![objc_getAssociatedObject(self,&kMiniMovedKey)boolValue]){
        objc_setAssociatedObject(self,&kMiniMovedKey,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        self.alpha=.4;
        self.transform=CGAffineTransformMakeScale(.88,.88);
        [UIView animateWithDuration:.5 delay:0 usingSpringWithDamping:.86 initialSpringVelocity:.25 options:UIViewAnimationOptionAllowUserInteraction animations:^{
            self.alpha=1;self.transform=CGAffineTransformIdentity;
        }completion:nil];
    }
}

%end

// The gradient container is what YT moves between top (player open) and
// bottom (docked); its layout pass is the reliable trigger for the mini
// bar's top-strip hide, since the bar's own bounds never change.
@interface YTMGradientBackgroundView:UIView@end
%hook YTMGradientBackgroundView
- (void)layoutSubviews{%orig;if(!YTMUMiniEnabled())return;Class miniCls=NSClassFromString(@"YTMMiniPlayerView");if(!miniCls)return;for(UIView*v in self.subviews){if([v isKindOfClass:miniCls])YTMUMiniTopVisibility(v);}}
%end
