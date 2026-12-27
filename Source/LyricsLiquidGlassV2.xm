#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import "YTMULiquidGlassPreferences.h"
#import "YTMUVisualStyle.h"
@interface YTMULyricsViewController:UIViewController
@property(nonatomic,strong)UITableView*tableView;
@property(nonatomic,strong)UIImageView*artworkImageView;
@property(nonatomic,strong)UIVisualEffectView*blurView;
@property(nonatomic,strong)UIView*darkOverlay;
@property(nonatomic,strong)UIView*landscapeArtPanel;
@property(nonatomic,strong)UIImageView*landscapeArtImageView;
@property(nonatomic,strong)UIView*landscapeInfoPanel;
@property(nonatomic,strong)UIView*landscapeProgressTrack;
@property(nonatomic,strong)UIView*landscapeProgressFill;
@property(nonatomic,strong)UIView*landscapeProgressKnob;
@property(nonatomic,strong)UIButton*landscapeExitButton;
@property(nonatomic,strong)UIButton*landscapePrevButton;
@property(nonatomic,strong)UIButton*landscapePlayButton;
@property(nonatomic,strong)UIButton*landscapeNextButton;
@property(nonatomic,strong)UIView*mergedVolumeView;
@property(nonatomic,strong)UIButton*mergedQueueButton;
@property(nonatomic,strong)UIButton*mergedLyricButton;
@property(nonatomic,strong)UIButton*mergedSingButton;
@end
// What this key controls: the ambient artwork backdrop (how much of the
// blurred cover reads through the wash), the table chrome, and -- since
// the build 542 port -- the merged page's control chrome as glass
// containers. The per-row "glass card" that used to live here is GONE
// and must not come back -- one rounded frosted box per lyric line read
// as a stack of notification cards, and it fought the whole point of
// the panel, which is text floating on a song-tinted backdrop. See the
// ownership note below for the values Source/LyricsSheet.x owns and
// this file must not touch.
static BOOL YTMULyricsV2(void){return YTMULGFeatureEnabled(@"lyricsV2Enabled");}

// OWNERSHIP SPLIT (do not "fix" this by re-adding anything below).
// This hook runs AFTER %orig, so every property it touches WINS over
// Source/LyricsSheet.x, which tunes the same properties on every layout pass.
// The V2 zip hardcoded all of them, which silently undid three explicit
// requests: the dark-overlay alphas 0.22/0.40 (LyricsSheet.x:818/3085
// YTMUBgOverlayColor), the artwork-derived backdrop (LyricsSheet.x:800/1856/
// 3084 YTMUBgBaseColor) and the per-row bottom padding (LyricsSheet.x:832 +
// the bottomPad recompute at 2738/2769). It also dimmed artworkImageView to
// .46 while YTMULyricInk derives the lyric ink from the artwork's own mean
// colour, so the tint was computed against a backdrop the user never sees.
//
// So the backdrop strength and the table chrome stay here, and the four values
// LyricsSheet owns are left to LyricsSheet. The glass containers below
// only ADD backdrop views behind chrome LyricsSheet already framed; they
// never move, resize or recolour the controls themselves, and the
// transport glyphs stay bare (no filled circle on play, per the Vitrine
// size pass) -- the glass is the bar they float in, not a button fill.

// One glass backdrop per container, associated with the VC and framed
// from the controls it sits behind on every layout pass, so a song
// change re-tints it and a rotation re-frames it with no extra state.
static UIView *YTMUGlassBackdrop(YTMULyricsViewController *vc, const void *key,
                                 UIView *parent, UIView *below, CGRect frame) {
    if (!parent || CGRectIsEmpty(frame)) return nil;
    UIView *glass = objc_getAssociatedObject(vc, key);
    if (!glass) {
        glass = [[UIView alloc] initWithFrame:frame];
        glass.userInteractionEnabled = NO;
        glass.layer.cornerCurve = kCACornerCurveContinuous;
        glass.layer.borderWidth = 0.75;
        glass.layer.shadowColor = UIColor.blackColor.CGColor;
        glass.layer.shadowOpacity = 0.22;
        glass.layer.shadowRadius = 12;
        glass.layer.shadowOffset = CGSizeMake(0, 4);
        objc_setAssociatedObject(vc, key, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // Value-changed only: this runs from viewDidLayoutSubviews, and
    // same-value writes / unconditional reorders dirty-mark the host
    // and re-enter layout (the 0x8BADF00D watchdog class of bug).
    if (!CGRectEqualToRect(glass.frame, frame)) glass.frame = frame;
    CGFloat radius = MIN(CGRectGetWidth(frame), CGRectGetHeight(frame)) * 0.5;
    if (fabs(glass.layer.cornerRadius - radius) > 0.5)
        glass.layer.cornerRadius = radius;
    UIColor *fill = YTMUSongGlassFill(0.28);
    if (![glass.backgroundColor isEqual:fill]) glass.backgroundColor = fill;
    CGColorRef border = YTMUSongGlassBorder(0.38).CGColor;
    if (!CGColorEqualToColor(glass.layer.borderColor, border))
        glass.layer.borderColor = border;
    if (glass.superview != parent) {
        if (below && below.superview == parent) [parent insertSubview:glass belowSubview:below];
        else [parent insertSubview:glass atIndex:0];
    } else if (below && below.superview == parent) {
        NSUInteger glassIndex = [parent.subviews indexOfObject:glass];
        NSUInteger belowIndex = [parent.subviews indexOfObject:below];
        if (glassIndex != NSNotFound && belowIndex != NSNotFound &&
            glassIndex > belowIndex)
            [parent insertSubview:glass belowSubview:below];
    }
    return glass;
}
static char kTransportGlassKey, kCloseGlassKey,
            kLyricGlassKey, kQueueGlassKey, kSingGlassKey;

static void YTMULGSetFrameIfChanged(UIView *v, CGRect f) {
    if (v && !CGRectEqualToRect(v.frame, f)) v.frame = f;
}
static void YTMULGSetClearIfNeeded(UIView *v) {
    if (v && v.backgroundColor != UIColor.clearColor)
        v.backgroundColor = UIColor.clearColor;
}
%hook YTMULyricsViewController
- (void)viewDidLayoutSubviews{%orig;if(!YTMULyricsV2())return;if(self.artworkImageView){YTMULGSetFrameIfChanged(self.artworkImageView,self.view.bounds);if(self.artworkImageView.contentMode!=UIViewContentModeScaleAspectFill)self.artworkImageView.contentMode=UIViewContentModeScaleAspectFill;}YTMULGSetFrameIfChanged(self.blurView,self.view.bounds);
// Blur at FULL alpha: .82 leaked 18% of the sharp, aspect-fill-enlarged
// cover through, so the face stayed recognisable and its dark hair side
// formed a near-black block lyric contrast changed across (build 547
// video). The wash (LyricsSheet YTMUBgOverlayColor) evens what remains.
if(self.blurView.alpha!=1.0)self.blurView.alpha=1.0;YTMULGSetFrameIfChanged(self.darkOverlay,self.view.bounds);
// Dither down from .48: the sage/red speckle was visible texture over
// the lyrics, not anti-banding. Only over a real overlay in the
// hierarchy -- applying it against a detached overlay reorders the
// backdrop stack on every layout pass.
if(self.darkOverlay&&self.darkOverlay.superview==self.view)
    YTMULGApplyDither(self.view,self.darkOverlay,.16);
// One continuous backdrop behind header and lyrics: no separate header
// band. The artwork/blur/wash already span view.bounds; make sure the
// table header and the merged panels never paint their own background
// over it, which is what drew the hard horizontal seam under the header.
YTMULGSetClearIfNeeded(self.tableView.tableHeaderView);
YTMULGSetClearIfNeeded(self.landscapeArtPanel);
YTMULGSetClearIfNeeded(self.landscapeInfoPanel);
YTMULGSetClearIfNeeded(self.tableView);
if(self.tableView.separatorStyle!=UITableViewCellSeparatorStyleNone)self.tableView.separatorStyle=UITableViewCellSeparatorStyleNone;
if(self.tableView.showsVerticalScrollIndicator)self.tableView.showsVerticalScrollIndicator=NO;
    // Slow drift on the lyrics backdrop too (same 24s ease-in-out loop as
    // the player's field; once per view thanks to the key check).
    if(self.artworkImageView&&!UIAccessibilityIsReduceMotionEnabled()&&![self.artworkImageView.layer animationForKey:@"ytmuLyricsDrift"]){
        CABasicAnimation *drift=[CABasicAnimation animationWithKeyPath:@"transform.scale"];
        drift.fromValue=@1.0; drift.toValue=@1.07; drift.duration=26;
        drift.autoreverses=YES; drift.repeatCount=HUGE_VALF;
        drift.timingFunction=[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [self.artworkImageView.layer addAnimation:drift forKey:@"ytmuLyricsDrift"];
    }
    // Merged-page glass containers. Only when the merged chrome is
    // actually framed (portrait merged or landscape info panel); a
    // zero/hidden control means this layout is not that page.
    UIView *info = self.landscapeInfoPanel;
    if (info && !info.hidden && self.landscapePlayButton &&
        !CGRectIsEmpty(self.landscapePlayButton.frame)) {
        // Transport: one capsule behind the bare glyph trio. The inset is
        // tighter than the old -18/-8: with 44pt frames the capsule was
        // mostly empty glass crowding the seek bar and the volume row.
        CGRect trio = CGRectUnion(self.landscapePrevButton.frame,
                                  self.landscapeNextButton.frame);
        trio = CGRectUnion(trio, self.landscapePlayButton.frame);
        YTMUGlassBackdrop(self, &kTransportGlassKey, info,
                          self.landscapePrevButton,
                          CGRectInset(trio, -14, -6));
        // Volume: NO glass pill. The pill outline around the slider's own
        // pill track/thumb was a double layer that made the volume row
        // louder than the seek bar; LyricsSheet now frames the slider
        // between speaker glyphs with a small thumb and thin track, and it
        // floats bare like the seek bar above it.
        // Close + bottom row: glass circles behind the bare glyphs.
        if (self.landscapeExitButton && !self.landscapeExitButton.hidden &&
            !CGRectIsEmpty(self.landscapeExitButton.frame)) {
            YTMUGlassBackdrop(self, &kCloseGlassKey,
                              self.landscapeExitButton.superview ?: self.view,
                              self.landscapeExitButton,
                              CGRectInset(self.landscapeExitButton.frame, -4, -4));
        }
        if (self.mergedLyricButton && !self.mergedLyricButton.hidden &&
            !CGRectIsEmpty(self.mergedLyricButton.frame)) {
            YTMUGlassBackdrop(self, &kLyricGlassKey, info,
                              self.mergedLyricButton,
                              CGRectInset(self.mergedLyricButton.frame, -2, -2));
        }
        if (self.mergedSingButton && !self.mergedSingButton.hidden &&
            !CGRectIsEmpty(self.mergedSingButton.frame)) {
            YTMUGlassBackdrop(self, &kSingGlassKey, info,
                              self.mergedSingButton,
                              CGRectInset(self.mergedSingButton.frame, -2, -2));
        }
        if (self.mergedQueueButton && !self.mergedQueueButton.hidden &&
            !CGRectIsEmpty(self.mergedQueueButton.frame)) {
            YTMUGlassBackdrop(self, &kQueueGlassKey, info,
                              self.mergedQueueButton,
                              CGRectInset(self.mergedQueueButton.frame, -2, -2));
        }
        // Progress: geometry only. Colours are LyricsSheet's
        // (ytmu_applySeekColors -- softened song accent for fill/knob/
        // elapsed, neutral track); repainting them here with the raw
        // accent after every layout is what made the knob neon-red on a
        // saturated cover while the times stayed grey. The knob keeps its
        // song-glass ring.
        if (self.landscapeProgressTrack) {
            CGFloat r = CGRectGetHeight(self.landscapeProgressTrack.bounds) * 0.5;
            if (fabs(self.landscapeProgressTrack.layer.cornerRadius - r) > 0.5)
                self.landscapeProgressTrack.layer.cornerRadius = r;
            if (self.landscapeProgressTrack.layer.cornerCurve != kCACornerCurveContinuous)
                self.landscapeProgressTrack.layer.cornerCurve = kCACornerCurveContinuous;
        }
        if (self.landscapeProgressFill) {
            CGFloat r = CGRectGetHeight(self.landscapeProgressFill.bounds) * 0.5;
            if (fabs(self.landscapeProgressFill.layer.cornerRadius - r) > 0.5)
                self.landscapeProgressFill.layer.cornerRadius = r;
            if (self.landscapeProgressFill.layer.cornerCurve != kCACornerCurveContinuous)
                self.landscapeProgressFill.layer.cornerCurve = kCACornerCurveContinuous;
        }
        if (self.landscapeProgressKnob) {
            CGFloat r = CGRectGetHeight(self.landscapeProgressKnob.bounds) * 0.5;
            if (fabs(self.landscapeProgressKnob.layer.cornerRadius - r) > 0.5)
                self.landscapeProgressKnob.layer.cornerRadius = r;
            if (self.landscapeProgressKnob.layer.borderWidth != 0.75)
                self.landscapeProgressKnob.layer.borderWidth = 0.75;
            CGColorRef border = YTMUSongGlassBorder(0.6).CGColor;
            if (!CGColorEqualToColor(self.landscapeProgressKnob.layer.borderColor, border))
                self.landscapeProgressKnob.layer.borderColor = border;
        }
        // Thumbnail: glass edge + lift so it reads as a card on the
        // backdrop, matching the real thumbView that lands on it.
        if (self.landscapeArtImageView && !CGRectIsEmpty(self.landscapeArtImageView.frame)) {
            if (self.landscapeArtImageView.layer.borderWidth != 0.75)
                self.landscapeArtImageView.layer.borderWidth = 0.75;
            CGColorRef border = YTMUSongGlassBorder(0.45).CGColor;
            if (!CGColorEqualToColor(self.landscapeArtImageView.layer.borderColor, border))
                self.landscapeArtImageView.layer.borderColor = border;
            if (self.landscapeArtImageView.layer.cornerCurve != kCACornerCurveContinuous)
                self.landscapeArtImageView.layer.cornerCurve = kCACornerCurveContinuous;
        }
    }
}
%end
