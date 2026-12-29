#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <MediaPlayer/MediaPlayer.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "YTMULiquidGlassPreferences.h"
#import "YTMUVisualStyle.h"
#import "LyricsShared.h"

static BOOL PlayerV2(void){return YTMULGFeatureEnabled(@"fullPlayerV2Enabled");}
// The associated-object keys. They must be the ADDRESS of something with static
// storage duration, and each key must be a DISTINCT address -- two variables
// initialized from their own names would be two addresses holding the same
// value, which is not what a unique key is. A `static const void *kGlass =
// &kGlass;` cannot even compile: forming `void **` out of a `const void *` is
// an error, and the whole file died at :7 before a single hook was installed.
static char kGlassKey;
static char kAnimatedKey;
static char kFieldKey;
static char kGlyphKey;
static char kGlyphSymKey;
static char kStockGlyphKey;
static char kTransportRoleKey;
static char kSpectrumKey;
static char kSpectrumLinkKey;
static char kVolumeKey;
static char kFieldArtKey;
static char kFieldImageKey;
static char kFooterKey;
static char kMorphingKey;
static char kTitleRetryKey;
static const void *kGlass = &kGlassKey;
static const void *kAnimated = &kAnimatedKey;
static const void *kField = &kFieldKey;

// SONG-GLASS, second attempt. The first attempt here was a constant (magenta
// border, violet shadow) that read as hot pink on Midnight Future's blue and
// as purple on Suki's grey-white. The second was "neutral chrome": the
// constant moved into YTMULGGlassFill/YTMULGGlassBorder -- sage/olive, a
// yellow-green the cover still cannot match -- and the play/selected controls
// kept a hardcoded red. A blue cover got yellow glass and red buttons, which
// is the same complaint one colour palette later. NOW every player chrome
// colour derives from the sampled artwork through the YTMUSongGlass* helpers
// in YTMUVisualStyle.h: the cover's hue, clamped into a glassy band for the
// fills and lifted for the play/selected accents; the olive/sage/red
// constants survive ONLY as the no-artwork or near-grey fallback. Shadows
// stay black (a coloured shadow is the violet-magenta mistake again) and
// YTMPlayerCarouselCell's artwork ring stays white for the same reason.
// Source/QueueLiquidGlassV2.xm is the other place a song colour is wanted,
// and it samples the row's own thumbnail instead of the published mean.

static UIVisualEffectView*Glass(UIView*h,UIBlurEffectStyle style){
    UIVisualEffectView*g=objc_getAssociatedObject(h,kGlass);
    // NEUTRAL GLASS NOW: the song-derived fill never reliably matched the
    // player's own artwork backdrop (the "color is still wrong" report), so
    // the fill is transparent and the border is the same white the artwork
    // ring wears. The song accent survives exactly where it is MEANT to be
    // loud: the play button and the selected tab.
    if(!g){g=[[UIVisualEffectView alloc]initWithEffect:[UIBlurEffect effectWithStyle:style]];g.userInteractionEnabled=NO;g.backgroundColor=UIColor.clearColor;g.contentView.backgroundColor=UIColor.clearColor;g.clipsToBounds=YES;[h insertSubview:g atIndex:0];objc_setAssociatedObject(h,kGlass,g,OBJC_ASSOCIATION_RETAIN_NONATOMIC);}
    return g;
}
// Mutate-only-on-change helpers. Setting frame/border/background or
// reordering subviews inside layoutSubviews marks the host dirty and
// schedules another layout pass; doing it unconditionally every pass
// is an endless layout loop (watchdog 0x8BADF00D, 2026-12-27).
static void YTMUSetBg(UIView*v,UIColor*c){if(v.backgroundColor!=c)v.backgroundColor=c;}
static void YTMUSetLayerBg(CALayer*l,CGColorRef c){if(l.backgroundColor!=c)l.backgroundColor=c;}
static void ApplyGlass(UIView*h,CGRect f,CGFloat r,CGFloat border){
    UIVisualEffectView*g=Glass(h,UIBlurEffectStyleSystemChromeMaterialDark);
    if(g.hidden)g.hidden=NO;
    if(!CGRectEqualToRect(g.frame,f))g.frame=f;
    if(g.layer.cornerRadius!=r)g.layer.cornerRadius=r;
    if(g.layer.cornerCurve!=kCACornerCurveContinuous)g.layer.cornerCurve=kCACornerCurveContinuous;
    if(g.layer.borderWidth!=.7)g.layer.borderWidth=.7;
    CGColorRef bc=[UIColor colorWithWhite:1 alpha:border].CGColor;
    if(!g.layer.borderColor||!CGColorEqualToColor(g.layer.borderColor,bc))g.layer.borderColor=bc;
    if(h.subviews.firstObject!=g)if(h.subviews.firstObject!=g)[h sendSubviewToBack:g];
    YTMUSetBg(h,UIColor.clearColor);YTMUSetLayerBg(h.layer,UIColor.clearColor.CGColor);
}
// A real circle, tap target untouched. The header icons are NOT all square --
// the cast button's bounds are wider than they are tall -- so MIN(w,h)/2 on its
// own renders a pill, and the old MIN(22,...) cap turned every icon bigger than
// 44pt into a rounded RECTANGLE. That cap is what made the cast button a
// square. The blur is instead a centred square of side MIN(w,h,44): same frame,
// same hit area, circle on screen. Capped at 44 so a wide button cannot grow a
// circle bigger than the header it sits in.
static void ApplyCircle(UIView*h,CGFloat border){
    CGFloat side=MIN(MIN(CGRectGetWidth(h.bounds),CGRectGetHeight(h.bounds)),44.0);
    if(side<8)return;// laid out but not sized yet: a 0x0 blur is not a circle
    ApplyGlass(h,CGRectMake((CGRectGetWidth(h.bounds)-side)/2.0,(CGRectGetHeight(h.bounds)-side)/2.0,side,side),side/2.0,border);
}
static void ApplyDrop(UIView*v,CGFloat opacity,CGFloat radius,CGFloat dy){
    if(v.layer.shadowOpacity==opacity&&v.layer.shadowRadius==radius&&v.layer.shadowOffset.height==dy)return;
    v.layer.shadowColor=UIColor.blackColor.CGColor;v.layer.shadowOpacity=opacity;v.layer.shadowRadius=radius;v.layer.shadowOffset=CGSizeMake(0,dy);
}
static void YTMUSetHidden(UIView*v,BOOL h){if(v&&v.hidden!=h)v.hidden=h;}
static void YTMUSetAlpha(UIView*v,CGFloat a){if(v&&fabs(v.alpha-a)>.001)v.alpha=a;}
static void YTMUSetFrame(UIView*v,CGRect f){if(v&&!CGRectEqualToRect(v.frame,f))v.frame=f;}
// Merged lyrics present anywhere on the anchor's ancestor chain (the
// merged view is a direct subview of the watch host, an ancestor of
// every native player component; the window fallback host is the last
// ancestor). While it is present -- opening, open, or closing -- the
// morph owns the real native components: it either moves them in place
// or has recorded + hidden them for a clean swap-frame handoff. Our
// layout hooks must therefore freeze every frame/transform/alpha/
// hidden/z-order write that would fight that animation or resurrect
// hidden chrome over the merged page (the footer ghost: viewDidLayout
// set footer.hidden=!musicMode and brought it to front of the host,
// above the merged view, every pass). Cheap by construction: direct
// subviews of each ancestor only, no subtree walk, class cached.
static BOOL YTMUMergedLyricsPresent(UIView *anchor){
    if(!anchor)return NO;
    static Class mergedCls;
    static dispatch_once_t once;
    dispatch_once(&once,^{mergedCls=NSClassFromString(@"YTMUMergedLyricsView");});
    if(!mergedCls)return NO;
    for(UIView *u=anchor;u;u=u.superview){
        if([u isKindOfClass:mergedCls])return YES;
        for(UIView *s in u.subviews)
            if([s isKindOfClass:mergedCls])return YES;
    }
    return NO;
}
static UIView *YTMUMergedLyricsViewOn(UIView *anchor){
    if(!anchor)return nil;
    static Class mergedCls;
    static dispatch_once_t once;
    dispatch_once(&once,^{mergedCls=NSClassFromString(@"YTMUMergedLyricsView");});
    if(!mergedCls)return nil;
    for(UIView *u=anchor;u;u=u.superview){
        if([u isKindOfClass:mergedCls])return u;
        for(UIView *s in u.subviews)
            if([s isKindOfClass:mergedCls])return s;
    }
    return nil;
}
// Geometry-only off-screen test for the merged freeze: the morph
// fades recorded native chrome (possibly an ancestor of the strip)
// to alpha 0, so the alpha/hidden test below flips mid-morph, but
// the player rect stays full-screen until a real minimize parks or
// slides it away. Only geometry may break the freeze.
static BOOL YTMUPlayerGeometryOffScreen(UIView *strip,UIView *host){
    if(!strip.window)return YES;
    CGRect r=[strip convertRect:strip.bounds toView:nil];
    CGRect hit=CGRectIntersection(r,strip.window.bounds);
    if(CGRectGetWidth(hit)<300||CGRectGetHeight(hit)<80)return YES;
    if(host&&host!=strip){
        CGRect hr=[host convertRect:host.bounds toView:nil];
        CGRect hhit=CGRectIntersection(hr,strip.window.bounds);
        if(CGRectGetHeight(hhit)<320)return YES;
    }
    return NO;
}
static BOOL IsButton(UIView*v){return [v isKindOfClass:UIButton.class]||[NSStringFromClass(v.class) containsString:@"Button"];}
static NSString *YTMUTransportLabel(UIView*v){
    return [NSString stringWithFormat:@"%@ %@",v.accessibilityLabel?:@"",v.accessibilityIdentifier?:@""].lowercaseString;
}
static BOOL IsPlay(UIView*v){NSString*s=YTMUTransportLabel(v);return [s containsString:@"play"]||[s containsString:@"pause"];}
// Transport roles. ONE assignment, made by the controls view (which sees
// the whole row), stored on each button; the per-button MDC hooks only
// re-apply the stored role. The five-glyph row (play / rewind / play /
// fast-forward / play) came from the MDCButton hook re-deriving the role
// per button: its size clause (min dimension >= 64) had NO shuffle/repeat
// exclusion, so the wide edge buttons classified as play, and its label
// clause trusted "play" -- a substring shuffle ("shuffle play") and
// repeat ("repeat playlist") both carry. Worse, a nil symbol never
// restored the stock glyph, so one misclassification stuck for the life
// of the button. Role guessing from size/label is therefore gone: only
// the row-level pass (floating class, then largest non-aux, neighbours
// for prev/next) may call a button play.
typedef NS_ENUM(NSInteger, YTMUTransportRole) {
    YTMUTransportRoleUnknown = 0,
    YTMUTransportRoleAux,   // shuffle / repeat: stock glyph + state ink stay
    YTMUTransportRolePrev,
    YTMUTransportRolePlay,
    YTMUTransportRoleNext,
};
static YTMUTransportRole YTMUStoredRole(UIView*v){
    return (YTMUTransportRole)[objc_getAssociatedObject(v,&kTransportRoleKey) integerValue];
}
static BOOL YTMUIsAuxTransport(UIView*v){
    NSString *cls=NSStringFromClass(v.class);
    if([cls containsString:@"Shuffle"]||[cls containsString:@"Loop"]||[cls containsString:@"Repeat"])return YES;
    NSString *s=YTMUTransportLabel(v);
    return [s containsString:@"shuffle"]||[s containsString:@"repeat"]||[s containsString:@"loop"]
        ||[s containsString:@"隨機"]||[s containsString:@"随机"]
        ||[s containsString:@"循環"]||[s containsString:@"循环"]
        ||[s containsString:@"重複"]||[s containsString:@"重复"];
}
static BOOL YTMUIsPausedLabel(UIView*v){
    NSString *s=YTMUTransportLabel(v);
    return [s containsString:@"pause"]||[s containsString:@"暫停"]||[s containsString:@"暂停"];
}
// Bare-glyph transport, applied at the BUTTON level. Styling from the
// controls view's layoutSubviews lost to the buttons themselves: they are
// MDCButtons (play is the floating variant), and MDC/YT repaint the filled
// circle, the scheme ink (the teal prev/next on a wine-red page) and the
// stock glyph in the button's own layout pass, which runs after the
// superview's. So the superview pass only picks roles; this helper does
// the painting, and the MDCButton hooks below re-run it after %orig.
// Ink is neutral white, matching shuffle/repeat and the footer row: the
// song-accent tint is exactly what clashed, and the sampled mean's hue is
// not reliable enough to ink the primary controls. Play glyph 44pt, skip
// 32pt per the settled design; button frames (hit areas) are untouched.
// Prev/next are backward.end/forward.end (bar + triangle = track skip);
// plain backward/forward.fill are the double-triangle seek glyphs the
// device video showed.
// Reentrancy guard: this runs inside MDCButton/MDCFloatingButton
// layoutSubviews and the controls-view layout pass. Touching
// UIButton.imageView (lazy-create) or setImage: inside layout makes
// UIKit run layoutBelowIfNeeded, which re-enters these hooks --
// infinite recursion, stack-guard EXC_BAD_ACCESS on launch
// (2026-12-27 crash log). Never use .imageView here; currentImage
// does not create anything, and the guard caps any other
// layout-triggering mutation to one level.
static BOOL sYTMUBareTransportActive;
static void YTMUBareTransport(UIView *v, YTMUTransportRole role){
    if(sYTMUBareTransportActive)return;
    sYTMUBareTransportActive=YES;
    @try{
    UIVisualEffectView *g=objc_getAssociatedObject(v,kGlass);
    if(g&&!g.hidden)g.hidden=YES;
    YTMUSetBg(v,UIColor.clearColor);
    YTMUSetLayerBg(v.layer,UIColor.clearColor.CGColor);
    if(v.layer.borderWidth!=0)v.layer.borderWidth=0;
    if(role==YTMUTransportRoleAux||role==YTMUTransportRoleUnknown){
        // Shuffle/repeat keep their own icons AND their on/off ink: no
        // tint/ink forcing, no shape-layer clearing (the repeat-one
        // badge / selected dot may live there). The one repair owed is
        // undoing a glyph WE injected under an earlier misread role:
        // restore the stock image saved before that injection, once,
        // then forget both so YT's own state swaps pass through.
        if([v isKindOfClass:[UIButton class]]){
            UIButton *b=(UIButton *)v;
            UIImage *injected=objc_getAssociatedObject(v,&kGlyphKey);
            if(injected&&b.currentImage==injected){
                // Deferred + coalesced like the glyph injection below:
                // setImage: inside layout re-dirties the button.
                static char kGlyphRestoreKey;
                if(!objc_getAssociatedObject(v,&kGlyphRestoreKey)){
                    objc_setAssociatedObject(v,&kGlyphRestoreKey,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    UIImage *stock=objc_getAssociatedObject(v,&kStockGlyphKey);
                    __weak UIButton *wb=b;
                    dispatch_async(dispatch_get_main_queue(),^{
                        UIButton *b=wb; if(!b)return;
                        objc_setAssociatedObject(b,&kGlyphRestoreKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        // Role may have flipped back while queued; only
                        // restore if the injected glyph is still ours
                        // to undo and the row still calls this aux.
                        if(YTMUStoredRole(b)!=YTMUTransportRoleAux&&
                           YTMUStoredRole(b)!=YTMUTransportRoleUnknown)return;
                        if(b.currentImage!=objc_getAssociatedObject(b,&kGlyphKey))return;
                        [b setImage:stock forState:UIControlStateNormal];
                        [b setImage:stock forState:UIControlStateHighlighted];
                        [b setImage:stock forState:UIControlStateSelected];
                        objc_setAssociatedObject(b,&kGlyphKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        objc_setAssociatedObject(b,&kGlyphSymKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        objc_setAssociatedObject(b,&kStockGlyphKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    });
                }
            }
        }
        return;
    }
    // Pure white ink, no song-accent tint on the primary trio (the
    // player page's white is the reference the merged page matches).
    if(v.tintColor!=UIColor.whiteColor)v.tintColor=UIColor.whiteColor;
    if([v respondsToSelector:@selector(setInkColor:)]){
        // Read back before writing: an unconditional setInkColor: in
        // every layout pass is a layout-loop mutation, but skipping on
        // a cached flag would miss MDC repainting its scheme ink.
        id ink=[v respondsToSelector:@selector(inkColor)]
            ? ((id (*)(id,SEL))objc_msgSend)(v,@selector(inkColor)) : nil;
        if(![ink isEqual:UIColor.whiteColor])
            ((void (*)(id,SEL,id))objc_msgSend)(v,@selector(setInkColor:),UIColor.whiteColor);
    }
    // The filled circle is not always backgroundColor: MDC paints it via a
    // shape sublayer / background subview. Clear every non-glyph fill.
    for(CALayer *layer in v.layer.sublayers){
        if([layer isKindOfClass:[CAShapeLayer class]]){
            CAShapeLayer *sl=(CAShapeLayer *)layer;
            if(sl.fillColor&&!CGColorEqualToColor(sl.fillColor,UIColor.clearColor.CGColor))sl.fillColor=UIColor.clearColor.CGColor;
            if(sl.strokeColor&&!CGColorEqualToColor(sl.strokeColor,UIColor.clearColor.CGColor))sl.strokeColor=UIColor.clearColor.CGColor;
        }
    }
    for(UIView *sub in v.subviews){
        if([sub isKindOfClass:[UIImageView class]]||[sub isKindOfClass:[UILabel class]])continue;
        YTMUSetBg(sub,UIColor.clearColor);
        YTMUSetLayerBg(sub.layer,UIColor.clearColor.CGColor);
        for(CALayer *layer in sub.layer.sublayers){
            if([layer isKindOfClass:[CAShapeLayer class]]){
                CAShapeLayer *sl=(CAShapeLayer *)layer;
                if(sl.fillColor&&!CGColorEqualToColor(sl.fillColor,UIColor.clearColor.CGColor))sl.fillColor=UIColor.clearColor.CGColor;
                if(sl.strokeColor&&!CGColorEqualToColor(sl.strokeColor,UIColor.clearColor.CGColor))sl.strokeColor=UIColor.clearColor.CGColor;
            }
        }
    }
    if([v isKindOfClass:[UIButton class]]){
        UIButton *b=(UIButton *)v;
        BOOL play=(role==YTMUTransportRolePlay);
        NSString *sym=play?(YTMUIsPausedLabel(v)?@"pause.fill":@"play.fill")
            :(role==YTMUTransportRolePrev?@"backward.end.fill":@"forward.end.fill");
        UIImage *stored=objc_getAssociatedObject(v,&kGlyphKey);
        NSString *storedSym=objc_getAssociatedObject(v,&kGlyphSymKey);
        // Replace when YT repainted its stock glyph over ours
        // (currentImage != stored) OR when the wanted symbol changed
        // under our own glyph (play<->pause label flip with no repaint:
        // currentImage == stored, so the old check alone stuck).
        if(b.currentImage!=stored||![sym isEqualToString:storedSym]){
            // setImage: inside layout marks the button dirty; YT
            // repaints its stock glyph in its own layout, so the two
            // fought every pass -- endless layout, watchdog kill.
            // Defer the swap out of layout, coalesced per button.
            static char kGlyphPendingKey;
            if(!objc_getAssociatedObject(v,&kGlyphPendingKey)){
                objc_setAssociatedObject(v,&kGlyphPendingKey,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if(b.currentImage&&b.currentImage!=stored)
                    objc_setAssociatedObject(v,&kStockGlyphKey,b.currentImage,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                __weak UIButton *wb=b;
                dispatch_async(dispatch_get_main_queue(),^{
                    UIButton *b=wb; if(!b)return;
                    objc_setAssociatedObject(b,&kGlyphPendingKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    static NSMutableDictionary *symCache;
                    if(!symCache)symCache=[NSMutableDictionary dictionary];
                    NSString *cacheKey=[NSString stringWithFormat:@"%@|%d",sym,play?44:32];
                    UIImage *img=symCache[cacheKey];
                    if(!img){
                        UIImageSymbolConfiguration *cfg=[UIImageSymbolConfiguration configurationWithFont:[UIFont systemFontOfSize:(play?44.:32.) weight:UIFontWeightRegular]];
                        // No backward/forward.fill fallback: those are
                        // the double-triangle SEEK glyphs, and a wrong
                        // symbol is worse than keeping the stock one.
                        // backward.end/forward.end/play/pause.fill are
                        // iOS 13+, always present where this runs.
                        img=[[UIImage systemImageNamed:sym withConfiguration:cfg]
                            imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
                        if(img)symCache[cacheKey]=img;
                    }
                    if(img&&b.currentImage!=img){
                        [b setImage:img forState:UIControlStateNormal];
                        [b setImage:img forState:UIControlStateHighlighted];
                        [b setImage:img forState:UIControlStateSelected];
                        objc_setAssociatedObject(b,&kGlyphKey,img,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        objc_setAssociatedObject(b,&kGlyphSymKey,sym,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    }
                });
            }
        }
        // Existing image subview only -- b.imageView would lazy-create
        // it and re-enter layout (see guard note above).
        for(UIView *sub in b.subviews)if([sub isKindOfClass:[UIImageView class]]){
            if(sub.tintColor!=UIColor.whiteColor)sub.tintColor=UIColor.whiteColor;
            if(((UIImageView *)sub).contentMode!=UIViewContentModeCenter)((UIImageView *)sub).contentMode=UIViewContentModeCenter;
        }
        if(b.contentHorizontalAlignment!=UIControlContentHorizontalAlignmentCenter)b.contentHorizontalAlignment=UIControlContentHorizontalAlignmentCenter;
        if(b.contentVerticalAlignment!=UIControlContentVerticalAlignmentCenter)b.contentVerticalAlignment=UIControlContentVerticalAlignmentCenter;
        if(b.currentTitle.length&&![b.currentTitleColor isEqual:UIColor.whiteColor]){
            [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
            [b setTitleColor:UIColor.whiteColor forState:UIControlStateHighlighted];
            [b setTitleColor:UIColor.whiteColor forState:UIControlStateSelected];
        }
    }
    }@finally{sYTMUBareTransportActive=NO;}
}
static BOOL YTMUInPlayerControls(UIView *v){
    for(UIView *u=v.superview;u;u=u.superview)
        if([NSStringFromClass(u.class) isEqualToString:@"YTMPlayerControlsView"])return YES;
    return NO;
}
static BOOL IsArtwork(UIView*v){Class c=NSClassFromString(@"YTImageView");return (c&&[v isKindOfClass:c])||([v isKindOfClass:UIImageView.class]&&((UIImageView*)v).image);}
static BOOL KeepBg(NSString*n){return [n hasPrefix:@"YTMGradientScrim"]||[n hasPrefix:@"YTPlayerView"]||[n hasPrefix:@"MLHAMIO"]||[n hasPrefix:@"YTMVideoOverlay"]||[n hasPrefix:@"MPV"]||[n hasPrefix:@"YTVolumeBar"]||[n hasPrefix:@"YTVRCaptionOverlay"];}
// The seek bar must be skipped as a SUBTREE, not as a node. YTMStoryboardScrubber
// does not paint itself: its track is three plain UIViews inside it (dump
// 22-38-55, song 25.49s of 3:27 = 12.3% and the "elapsed" child measured 47pt
// of the 388pt track) -- a node-only exemption still recursed into those
// children and cleared their backgroundColor, so the bar went transparent and
// the full player showed no progress bar at all. Same for a Slider.
static void ClearRoot(UIView*r,NSInteger d){if(!r||d>7)return;static Class mergedCls;static dispatch_once_t once;dispatch_once(&once,^{mergedCls=NSClassFromString(@"YTMUMergedLyricsView");});for(UIView*v in r.subviews){NSString*n=NSStringFromClass(v.class);if(mergedCls&&[v isKindOfClass:mergedCls])continue;if((v.tag>=7318&&v.tag<=7322)||(v.tag>=7360&&v.tag<=7363)||v.tag==8577||v.tag==8580||KeepBg(n))continue;if([v isKindOfClass:UIVisualEffectView.class])continue;if([n containsString:@"Slider"]||[n containsString:@"Scrubber"])continue;if(!IsArtwork(v)&&![v isKindOfClass:UILabel.class]&&!IsButton(v)){YTMUSetBg(v,UIColor.clearColor);if(v.opaque)v.opaque=NO;}ClearRoot(v,d+1);}}
static void Enter(UIView*v){
    if([objc_getAssociatedObject(v,kAnimated)boolValue])return;
    objc_setAssociatedObject(v,kAnimated,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if(UIAccessibilityIsReduceMotionEnabled())return;
    // The spring/grow runs on the WATCH view (the dump-verified
    // full-screen host), not NPVC.view: NPVC.view is only the bottom
    // strip, so springing it alone read as a fast incoherent pop while
    // the carousel/header siblings stayed put (screen-recording
    // feedback). Softer spring to match the reference's grown entrance.
    UIView *host=v;
    @try{
        UIViewController *vc=[v _viewControllerForAncestor];
        id parent=vc?[vc valueForKey:@"parentViewController"]:nil;
        if(parent&&[parent respondsToSelector:@selector(view)]){
            UIView *pv=[parent valueForKey:@"view"];
            if([pv isKindOfClass:[UIView class]])host=pv;
        }
    }@catch(NSException*e){host=v;}
    // Whole-page morph (up-level): the sheet itself springs from a
    // mini-bar-shaped rest pose (scale anchored bottom) while the
    // REAL cover grows out of the mini tile, so cover + title +
    // controls + the artwork-field background rise together instead
    // of the cover popping over a flat fade. No clone/snapshot view
    // is animated while the original sits still (Chiu, 2026-12-27:
    // the components themselves must move, background included).
    // anchorPoint without position compensation shifts the layer by half
    // its height (Build 510: everything offset after the morph). Move
    // position with the anchor so the frame stays put; restore both.
    CGPoint oldAnchor=host.layer.anchorPoint;
    CGPoint oldPos=host.layer.position;
    host.layer.anchorPoint=CGPointMake(.5,1);
    host.layer.position=CGPointMake(oldPos.x+(oldAnchor.x-.5)*CGRectGetWidth(host.bounds),
                                  oldPos.y+(oldAnchor.y-1)*CGRectGetHeight(host.bounds));
    // No alpha=0 here: Enter runs from viewDidAppear, after the first
    // presented frame, so zeroing alpha flashed the whole player out
    // and back in. Scale-only spring from .97.
    host.transform=CGAffineTransformMakeScale(.97,.97);
    [UIView animateWithDuration:.55 delay:0 usingSpringWithDamping:.92 initialSpringVelocity:.16 options:UIViewAnimationOptionAllowUserInteraction animations:^{
        host.transform=CGAffineTransformIdentity;
    }completion:^(__unused BOOL f){
        host.layer.anchorPoint=oldAnchor;
        host.layer.position=oldPos;
    }];
    // Continuous mini-to-full morph: the REAL carousel artwork view
    // itself starts transformed onto the mini bar's tile rect and
    // springs back to identity in place -- no snapshot clone flying
    // while the original sits alpha-0 underneath. The mini bar is
    // dismissed by YT during the presentation, so only its tile's
    // frame (read from the still-in-hierarchy mini artwork, if YT
    // has not removed it yet) seeds the start pose; the view being
    // animated is the player's own cover throughout. Transform-only:
    // the artwork stays in its carousel cell (reparenting would fight
    // cell reuse / carousel scroll), and the carousel layout hook
    // freezes its distance scale/alpha while a merged page is up, so
    // nothing overwrites this transform mid-flight except that hook's
    // own rest pose once the morph lands.
    NSMutableArray *stack=[NSMutableArray arrayWithObject:host];
    UIView *artwork=nil;
    // Exclude our backdrop image views (7318-7322: dither/theme stack/
    // field): the field image is full-host >=240pt and DFS could pick
    // it as "the cover", springing the background instead of the art.
    while(stack.count){UIView *u=stack.lastObject;[stack removeLastObject];if(u.tag!=7317&&!(u.tag>=7318&&u.tag<=7322)&&u.tag!=7331&&u.tag!=7333&&[u isKindOfClass:UIImageView.class]&&((UIImageView*)u).image&&CGRectGetWidth(u.bounds)>=240&&CGRectGetHeight(u.bounds)>=240){artwork=u;break;}[stack addObjectsFromArray:u.subviews];}
    if(artwork){
        CGRect artWindow=[artwork convertRect:artwork.bounds toView:nil];
        CGRect miniRect=CGRectZero;
        {
            Class miniCls=NSClassFromString(@"YTMMiniPlayerView");
            UIView *mini=nil;
            NSMutableArray *wstack=[NSMutableArray array];
            for(UIWindow *win in UIApplication.sharedApplication.windows){if(win.windowScene.activationState!=UISceneActivationStateForegroundActive)continue;[wstack addObjectsFromArray:win.subviews];}
            while(wstack.count){
                UIView *u=wstack.lastObject;[wstack removeLastObject];
                if(miniCls&&[u isKindOfClass:miniCls]){mini=u;break;}
                [wstack addObjectsFromArray:u.subviews];
            }
            if(mini){
                NSMutableArray *mstack=[NSMutableArray arrayWithObject:mini];
                while(mstack.count){
                    UIView *u=mstack.lastObject;[mstack removeLastObject];
                    if([u isKindOfClass:UIImageView.class]&&((UIImageView*)u).image&&!u.hidden&&u.alpha>.5&&((UIImageView*)u).contentMode!=UIViewContentModeCenter){
                        CGRect r=[u convertRect:u.bounds toView:nil];
                        // Near-square tile only: the mini pause glyph's
                        // image view is in the 30-80pt range too, and
                        // seeding the cover flight from it (or from a
                        // button ancestor) lands the art on the button.
                        BOOL inControl=NO;
                        for(UIView *a=u.superview;a&&a!=mini;a=a.superview)
                            if([a isKindOfClass:UIControl.class]){inControl=YES;break;}
                        if(!inControl&&CGRectGetWidth(r)>=30&&CGRectGetWidth(r)<=80&&fabs(CGRectGetWidth(r)-CGRectGetHeight(r))<=8){miniRect=r;break;}
                    }
                    [mstack addObjectsFromArray:u.subviews];
                }
            }
        }
        if(!CGRectIsEmpty(miniRect)&&!CGRectIsEmpty(artWindow)&&
           CGRectGetWidth(artwork.bounds)>0){
            // Window-space delta/scale -> artwork transform. The
            // ancestor scale (host spring .95 x carousel rest scale)
            // is artWindow.width / bounds.width; the transform's
            // translation lives in superview space, so divide the
            // window delta by it, and the relative scale is simply
            // miniWidth / artWindow.width. Aspect is preserved by
            // the artwork's own AspectFit content mode.
            CGFloat ancestorScale=CGRectGetWidth(artWindow)/CGRectGetWidth(artwork.bounds);
            if(ancestorScale<=0)ancestorScale=1;
            CGFloat s=CGRectGetWidth(miniRect)/CGRectGetWidth(artWindow);
            CGFloat dx=(CGRectGetMidX(miniRect)-CGRectGetMidX(artWindow))/ancestorScale;
            CGFloat dy=(CGRectGetMidY(miniRect)-CGRectGetMidY(artWindow))/ancestorScale;
            objc_setAssociatedObject(artwork,&kMorphingKey,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            artwork.transform=CGAffineTransformConcat(
                CGAffineTransformMakeScale(s,s),
                CGAffineTransformMakeTranslation(dx,dy));
            // Corner radius rides the same flight: mini tile 7 -> the
            // carousel card's 12, on the real layer.
            CGFloat restRadius=artwork.layer.cornerRadius>0?artwork.layer.cornerRadius:12;
            artwork.layer.cornerRadius=7;
            [UIView animateWithDuration:.5 delay:.05 usingSpringWithDamping:.94 initialSpringVelocity:.12
                                options:UIViewAnimationOptionBeginFromCurrentState|UIViewAnimationOptionAllowUserInteraction
                             animations:^{
                artwork.transform=CGAffineTransformIdentity;
                artwork.layer.cornerRadius=restRadius;
            } completion:^(__unused BOOL f){
                // Interrupted (quick dismiss / merged open): land the
                // real view at its rest pose, never parked transformed.
                artwork.transform=CGAffineTransformIdentity;
                artwork.layer.cornerRadius=restRadius;
                objc_setAssociatedObject(artwork,&kMorphingKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }];
        }else{
            objc_setAssociatedObject(artwork,&kMorphingKey,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            artwork.transform=CGAffineTransformMakeScale(.95,.95);artwork.alpha=.6;
            [UIView animateWithDuration:.5 delay:.05 usingSpringWithDamping:.92 initialSpringVelocity:.14 options:UIViewAnimationOptionAllowUserInteraction animations:^{artwork.transform=CGAffineTransformIdentity;artwork.alpha=1;}completion:^(__unused BOOL f){objc_setAssociatedObject(artwork,&kMorphingKey,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);}];
        }
    }
}

// Field softening: downscale-redraw then back up (cheap blur) once per
// artwork. The redraw also drops any tile-resizing mode YT's image cache
// put on the source, so the field is one stretched cover, never a grid.
static UIImage *YTMUBlurredArtwork(UIImage *img){
    if(!img||img.size.width<8||img.size.height<8)return img;
    CGSize small=CGSizeMake(MAX(8,img.size.width/12),MAX(8,img.size.height/12));
    UIGraphicsImageRenderer *rs=[[UIGraphicsImageRenderer alloc]initWithSize:small];
    UIImage *tiny=[rs imageWithActions:^(UIGraphicsImageRendererContext *c){ (void)c; [img drawInRect:CGRectMake(0,0,small.width,small.height)]; }];
    if(!tiny)return img;
    UIGraphicsImageRenderer *rb=[[UIGraphicsImageRenderer alloc]initWithSize:img.size];
    UIImage *soft=[rb imageWithActions:^(UIGraphicsImageRendererContext *c){ (void)c; [tiny drawInRect:CGRectMake(0,0,img.size.width,img.size.height)]; }];
    return soft?:img;
}

// Footer glyph row (Vitrine PlayerFooter pattern): three bare glyphs on
// the WATCH view (the dump-verified full-screen host: NPVC.view is only
// the bottom strip, carousel/header are its siblings). Everything stays
// the native control's action -- lyrics opens our merged page, cast
// forwards to the header's own cast button, queue probes NPVC selectors.
static void YTMUFooterInvoke(id obj, SEL sel) {
    if (!obj || !sel || ![obj respondsToSelector:sel]) return;
    ((void (*)(id, SEL))objc_msgSend)(obj, sel);
}
static UIButton *YTMUFooterGlyph(UIView *parent, id target, SEL act, NSString *sym, NSInteger tag) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.tag = tag;
    b.tintColor = [UIColor whiteColor];
    UIImage *img = nil;
    if (@available(iOS 13.0, *)) {
        static NSMutableDictionary *glyphCache;
        if (!glyphCache) glyphCache = [NSMutableDictionary dictionary];
        img = glyphCache[sym];
        if (!img) {
            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithFont:[UIFont systemFontOfSize:20 weight:UIFontWeightSemibold]];
            img = [[UIImage systemImageNamed:sym withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
            if (img) glyphCache[sym] = img;
        }
    }
    if (img) {
        // Created from a layout pass: defer setImage: out of layout.
        __weak UIButton *weakB = b;
        dispatch_async(dispatch_get_main_queue(),^{
            UIButton *bb = weakB;
            if (bb && bb.currentImage != img)
                [bb setImage:img forState:UIControlStateNormal];
        });
    } else {
        [b setTitle:sym forState:UIControlStateNormal];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:16];
    }
    [b addTarget:target action:act forControlEvents:UIControlEventTouchUpInside];
    [parent addSubview:b];
    return b;
}
static UIView *YTMUFooterFindCast(UIView *root) {
    if (!root) return nil;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    NSInteger visits = 0;
    while (stack.count && visits++ < 6000) {
        UIView *u = stack.lastObject; [stack removeLastObject];
        if (u.tag >= 7361 && u.tag <= 7363) continue;
        if (IsButton(u) && CGRectGetWidth(u.bounds) >= 24) {
            NSString *s = [NSString stringWithFormat:@"%@ %@", u.accessibilityLabel ?: @"", u.accessibilityIdentifier ?: @""].lowercaseString;
            if ([s containsString:@"cast"] || [s containsString:@"投放"]) return u;
        }
        [stack addObjectsFromArray:u.subviews];
    }
    return nil;
}

// Take the player-only backdrop/footer off the shared watch host.
// The field and footer live on the PARENT host (which stays in the
// hierarchy over/behind browse after minimize), and nothing removed
// them: the field kept painting the last published artwork behind
// home (the giant pause glyph, once the mini pause button had been
// sampled as cover art) and the footer glyph row floated over the
// home tab + tab bar through the exit morph. The associated objects
// stay on NPVC.view/host as storage; the next player layout re-adds.
static void YTMUTeardownPlayerChrome(UIViewController *vc) {
    UIView *field = objc_getAssociatedObject(vc.view, kField);
    if (field && field.superview) [field removeFromSuperview];
    CADisplayLink *link =
        objc_getAssociatedObject(vc.view, &kSpectrumLinkKey);
    if (link) {
        [link invalidate];
        objc_setAssociatedObject(vc.view, &kSpectrumLinkKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    UIView *host = nil;
    @try {
        id parent = [vc valueForKey:@"parentViewController"];
        if (parent && [parent respondsToSelector:@selector(view)])
            host = [parent valueForKey:@"view"];
    } @catch (NSException *e) { host = nil; }
    for (UIView *h in @[host ?: vc.view, vc.view]) {
        UIView *footer = objc_getAssociatedObject(h, &kFooterKey);
        if (footer) YTMUSetHidden(footer, YES);
    }
    if (field && field.superview) [field removeFromSuperview];
}

// YTMNowPlayingViewController's interface arrives via LyricsShared.h's stub
// header import (Headers/YTMNowPlayingViewController.h); do not re-declare it
// here -- a second full interface is a duplicate-definition error.
%hook YTMNowPlayingViewController
- (void)viewDidAppear:(BOOL)a{%orig;if(PlayerV2())Enter(self.view);}
- (void)viewWillDisappear:(BOOL)a{
    %orig;
    // Footer goes first (it floated over home through the exit
    // morph); the field stays for the dismissal animation itself
    // and comes down in viewDidDisappear / the layout guard below.
    UIView *host=nil;
    @try{
        id parent=[self valueForKey:@"parentViewController"];
        if(parent&&[parent respondsToSelector:@selector(view)])
            host=[parent valueForKey:@"view"];
    }@catch(NSException*e){host=nil;}
    UIView *footer=objc_getAssociatedObject(host?:self.view,&kFooterKey);
    if(footer)YTMUSetHidden(footer,YES);
}
- (void)viewDidDisappear:(BOOL)a{
    %orig;
    // Teardown only. The old morph-back animated the shared watch
    // host (alpha .7, scale .96) AFTER disappearing -- by then that
    // host is the home container, so home faded/shrank under the
    // mini bar. No post-disappear animation on a shared host.
    // A merged page still up at disappear (minimize delivered the
    // callback this time) closes instantly so its detach restores
    // the morph-hidden chrome; the layout geometry path covers
    // the minimize that never delivers disappear.
    UIView *merged=YTMUMergedLyricsViewOn(self.view);
    if(merged&&[merged respondsToSelector:@selector(ytmu_closeAnimated:)])
        ((void(*)(id,SEL,BOOL))objc_msgSend)(merged,@selector(ytmu_closeAnimated:),NO);
    YTMUTeardownPlayerChrome(self);
}
- (void)viewDidLayoutSubviews{%orig;if(!PlayerV2()||CGRectGetWidth(self.view.bounds)<300)return;YTMUSetBg(self.view,UIColor.clearColor);if(self.view.opaque)[self.view setOpaque:NO];
    // NPVC.view is only the bottom strip (title..transport); the carousel
    // and header are siblings under the parent watch view. Painting the
    // artwork field on the strip alone left a hard horizontal seam where
    // the strip begins, right at the title. The field (and the clearing
    // pass that lets it show through) therefore lives on the parent host,
    // full-bleed behind every sibling; the associated object stays on
    // self.view purely as storage so the spectrum tick finds it as before.
    UIView *fieldHost=self.view;
    @try{
        id parent=[self valueForKey:@"parentViewController"];
        if(parent&&[parent respondsToSelector:@selector(view)]){
            UIView *pv=[parent valueForKey:@"view"];
            if([pv isKindOfClass:[UIView class]]&&CGRectGetWidth(pv.bounds)>=300)fieldHost=pv;
        }
    }@catch(NSException*e){fieldHost=self.view;}
    // Merged page up (open or closing): the morph owns the real
    // components and the background. Freeze: no ClearRoot (it would
    // recurse into the merged page and clear its chrome fills), no
    // footer unhide/front (the duplicated bottom row ghost), no
    // field reorder. The field itself stays exactly where it is --
    // it IS the background both states share, not a clone to swap.
    BOOL mergedUp=YTMUMergedLyricsPresent(fieldHost);
    if(mergedUp){
        // Minimize with the merged page up: the freeze must not
        // block teardown. This return used to sit before the
        // on-screen test, so a swipe-down minimize (which does not
        // reliably deliver disappear) never tore the field/footer
        // down and never restored the chrome the morph hid --
        // home kept the player backdrop/footer state and reopening
        // could come back without header/time/controls. Geometry
        // says the player is genuinely gone: close the merged page
        // instantly (its detach restores native cover/title/artist
        // and recorded header/time/controls/footer verbatim and
        // clears the morph record), then tear our chrome down.
        if(YTMUPlayerGeometryOffScreen(self.view,fieldHost)){
            UIView *merged=YTMUMergedLyricsViewOn(fieldHost);
            if(merged&&[merged respondsToSelector:@selector(ytmu_closeAnimated:)])
                ((void(*)(id,SEL,BOOL))objc_msgSend)(merged,@selector(ytmu_closeAnimated:),NO);
            YTMUTeardownPlayerChrome(self);
            return;
        }
        // Full freeze: no field frame/image/hidden/reorder writes
        // while the morph ramps the merged backdrop over the field.
        // An artwork publish landing mid-morph used to swap the
        // field image in layout (background flash); the spectrum
        // strip is the only thing that still stands down.
        UIView *f=objc_getAssociatedObject(self.view,kField);
        UIView *s=f?objc_getAssociatedObject(f,&kSpectrumKey):nil;
        if(s)YTMUSetHidden(s,YES);
        return;
    }
    // Only while genuinely presented (same test as the theme
    // backdrop): NPVC lays out minimized/parked too, and painting
    // the field/footer then leaves them over browse. The minimize
    // path does not reliably deliver disappear, so layout is the
    // teardown that actually runs.
    {
        BOOL onScreen=self.view.window!=nil;
        if(onScreen){
            for(UIView *v=self.view;v;v=v.superview)
                if(v.hidden||v.alpha<0.05){onScreen=NO;break;}
        }
        if(onScreen){
            CGRect r=[self.view convertRect:self.view.bounds toView:nil];
            CGRect hit=CGRectIntersection(r,self.view.window.bounds);
            onScreen=CGRectGetWidth(hit)>=300&&CGRectGetHeight(hit)>=80;
            if(onScreen&&fieldHost!=self.view){
                CGRect hr=[fieldHost convertRect:fieldHost.bounds toView:nil];
                CGRect hhit=CGRectIntersection(hr,self.view.window.bounds);
                onScreen=CGRectGetHeight(hhit)>=320;
            }
        }
        if(!onScreen){YTMUTeardownPlayerChrome(self);return;}
    }
    ClearRoot(fieldHost,0);
    // Vitrine-style artwork field: the cover itself, softened, fills the
    // player behind every control. One view, created once; the image only
    // swaps when the cached artwork pointer changes.
    UIView *field=objc_getAssociatedObject(self.view,kField);
    UIImage *art=YTMULGCurrentArtwork();
    if(!field){
        field=[[UIView alloc]init]; field.userInteractionEnabled=NO; field.clipsToBounds=YES; field.alpha=.5; field.tag=7322;
        UIImageView *iv=[[UIImageView alloc]init]; iv.contentMode=UIViewContentModeScaleAspectFill; iv.clipsToBounds=YES; iv.tag=7319; [field addSubview:iv];
        objc_setAssociatedObject(field,&kFieldImageKey,iv,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if(!UIAccessibilityIsReduceMotionEnabled()){
            CABasicAnimation *drift=[CABasicAnimation animationWithKeyPath:@"transform.scale"];
            drift.fromValue=@1.0; drift.toValue=@1.08; drift.duration=24;
            drift.autoreverses=YES; drift.repeatCount=HUGE_VALF;
            drift.timingFunction=[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [iv.layer addAnimation:drift forKey:@"ytmuFieldDrift"];
        }
        CAGradientLayer *grad=[CAGradientLayer layer]; grad.colors=@[(id)[UIColor colorWithWhite:0 alpha:.42].CGColor,(id)[UIColor colorWithWhite:0 alpha:.80].CGColor]; grad.locations=@[@0,@1]; grad.name=@"ytmuFieldGradient"; [field.layer addSublayer:grad];
        objc_setAssociatedObject(self.view,kField,field,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if(field.superview!=fieldHost)[fieldHost insertSubview:field atIndex:0];
    else if(fieldHost.subviews.firstObject!=field)[fieldHost sendSubviewToBack:field];
    YTMUSetFrame(field,fieldHost.bounds);
    YTMUSetHidden(field,!art);
    // Cached image view, never viewWithTag: in layout (the tag search
    // also matched the theme backdrop's artwork view, same tag 7319).
    UIImageView *fieldImage=objc_getAssociatedObject(field,&kFieldImageKey);
    if(fieldImage){YTMUSetFrame(fieldImage,field.bounds);UIImage *srcArt=objc_getAssociatedObject(fieldImage,&kFieldArtKey);if(srcArt!=art){objc_setAssociatedObject(fieldImage,&kFieldArtKey,art,OBJC_ASSOCIATION_RETAIN_NONATOMIC);fieldImage.image=art?YTMUBlurredArtwork(art):nil;}}
    for(CALayer *layer in field.layer.sublayers){ if([layer.name isEqualToString:@"ytmuFieldGradient"]&&!CGRectEqualToRect(layer.frame,field.bounds)) layer.frame=field.bounds; }
    // Level-driven spectrum strip along the field's bottom edge. Heights
    // come from YTMUCurrentAudioLevel (server levels or the live tap peak);
    // with neither source the bars rest flat instead of animating a fake.
    UIView *strip = objc_getAssociatedObject(field, &kSpectrumKey);
    if (!strip) {
        strip = [[UIView alloc] init];
        strip.tag = 8577;
        strip.hidden = YES;
        strip.userInteractionEnabled = NO;
        [field addSubview:strip];
        for (NSUInteger i = 0; i < 28; i++) {
            UIView *bar = [[UIView alloc] init];
            bar.backgroundColor = [UIColor colorWithWhite:1 alpha:.45];
            bar.layer.cornerRadius = 1.5;
            bar.layer.cornerCurve = kCACornerCurveContinuous;
            [strip addSubview:bar];
        }
        objc_setAssociatedObject(field, &kSpectrumKey, strip, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // Link lives/dies with player visibility (teardown invalidates
    // it); recreate on return even though the strip itself persists.
    if (!UIAccessibilityIsReduceMotionEnabled() &&
        !objc_getAssociatedObject(self.view, &kSpectrumLinkKey)) {
        CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(ytmu_spectrumTick:)];
        [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        objc_setAssociatedObject(self.view, &kSpectrumLinkKey, link, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // The strip stays anchored to the NPVC strip's bottom edge (now in
    // host coordinates), not the full-bleed field's bottom, or it would
    // land on the footer glyph row. It starts hidden and the tick only
    // unhides it while a real level is present: at rest the 28 flat 3pt
    // bars read as a dashed line straight through the transport row.
    CGRect stripAnchor = (fieldHost == self.view) ? self.view.bounds
        : [self.view convertRect:self.view.bounds toView:fieldHost];
    YTMUSetFrame(strip,CGRectMake(16, CGRectGetMaxY(stripAnchor) - 76, CGRectGetWidth(field.bounds) - 32, 56));
    if (!art || mergedUp) YTMUSetHidden(strip,YES);
    // Vitrine-style in-place restyle (dump-verified hierarchy: NPVC.view
    // is the bottom strip; carousel/header/tab pages are siblings under
    // YTMWatchView). Native controls stay native -- we only declutter
    // and add the footer glyph row on the watch view.
    {
        UIView *host = nil;
        @try {
            id parent = [self valueForKey:@"parentViewController"];
            if (parent && [parent respondsToSelector:@selector(view)]) host = [parent valueForKey:@"view"];
        } @catch (NSException *e) { host = nil; }
        if (!host) host = self.view;
        // Merged up: footer/tab/ELM state was recorded + hidden by
        // the morph for its swap-frame restore; touching hidden,
        // frame or z-order here resurrects the player bottom row
        // over the merged page (frames f024-f041 ghost). Freeze the
        // whole block until the merged view leaves the hierarchy;
        // the morph's restore + the next pass here re-show cleanly.
        if (mergedUp) return;
        CGFloat hW = CGRectGetWidth(host.bounds), hH = CGRectGetHeight(host.bounds);
        BOOL portraitF = hW <= hH;
        // Hide the tab pages (the peek sheet under the controls).
        @try {
            id parent = [self valueForKey:@"parentViewController"];
            if (parent && [parent respondsToSelector:@selector(childViewControllers)]) {
                for (UIViewController *child in [parent valueForKey:@"childViewControllers"]) {
                    if ([NSStringFromClass(child.class) containsString:@"PlayerTab"] && child.isViewLoaded && child.view) {
                        YTMUSetHidden(child.view,YES);
                    }
                }
            }
        } @catch (NSException *e) { }
        // Hide the native action chip row (like/dislike/lyrics/comments/
        // save): the footer glyph row below replaces its lyrics/queue
        // jobs, and the Apple Music page has no chip row. The row is the
        // ELM container (dump: YTELMView 428x48 at y72 over an
        // ASCollectionView of chips) -- there is no ActionRow class.
        {
            NSMutableArray *astack = [NSMutableArray arrayWithObject:self.view];
            NSInteger avisits = 0;
            while (astack.count && avisits++ < 4000) {
                UIView *u = astack.lastObject; [astack removeLastObject];
                if ([NSStringFromClass(u.class) containsString:@"YTELMView"]) { YTMUSetHidden(u,YES); continue; }
                [astack addObjectsFromArray:u.subviews];
            }
        }
        // Music page = visible carousel at cover size somewhere on the
        // watch view (video mode replaces it with the video surface).
        BOOL musicMode = NO;
        if (portraitF) {
            NSMutableArray *mstack = [NSMutableArray arrayWithObject:host];
            NSInteger mvisits = 0;
            while (!musicMode && mstack.count && mvisits++ < 6000) {
                UIView *u = mstack.lastObject; [mstack removeLastObject];
                if (u.tag >= 7361 && u.tag <= 7363) continue;
                if (!u.hidden && u.alpha > .05 && CGRectGetWidth(u.bounds) >= 200 && CGRectGetHeight(u.bounds) >= 200 &&
                    [NSStringFromClass(u.class) containsString:@"Carousel"]) musicMode = YES;
                [mstack addObjectsFromArray:u.subviews];
            }
        }
        UIView *footer = objc_getAssociatedObject(host, &kFooterKey);
        if (!portraitF) {
            if (footer) YTMUSetHidden(footer,YES);
        } else {
            // Create on first portrait pass REGARDLESS of musicMode: the
            // carousel has no bounds yet on the first layout, and NPVC
            // may not lay out again for a while after that.
            if (!footer) {
                footer = [[UIView alloc] init];
                footer.tag = 7360;
                footer.backgroundColor = UIColor.clearColor;
                YTMUFooterGlyph(footer, self, @selector(ytmu_footerLyrics:), @"quote.bubble", 7361);
                YTMUFooterGlyph(footer, self, @selector(ytmu_footerCast:), @"airplayvideo", 7362);
                YTMUFooterGlyph(footer, self, @selector(ytmu_footerQueue:), @"list.bullet", 7363);
                objc_setAssociatedObject(host, &kFooterKey, footer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                [host addSubview:footer];
            }
            CGFloat safeBottom = 0;
            if (@available(iOS 11.0, *)) {
                safeBottom = host.safeAreaInsets.bottom;
                if (safeBottom == 0 && host.window) safeBottom = host.window.safeAreaInsets.bottom;
            }
            CGFloat fy = hH - safeBottom - 50;
            YTMUSetFrame(footer,CGRectMake(0, fy, hW, 44));
            YTMUSetHidden(footer,!musicMode);
            UIView *lb = [footer viewWithTag:7361]; if (lb) YTMUSetFrame(lb,CGRectMake(16, 0, 44, 44));
            UIView *cb = [footer viewWithTag:7362]; if (cb) { YTMUSetFrame(cb,CGRectMake(hW / 2.0 - 22, 0, 44, 44)); YTMUSetHidden(cb,!YTMUFooterFindCast(host)); }
            UIView *qb = [footer viewWithTag:7363]; if (qb) YTMUSetFrame(qb,CGRectMake(hW - 60, 0, 44, 44));
            if(host.subviews.lastObject!=footer)[host bringSubviewToFront:footer];
        }
    }
}
%new
- (void)ytmu_spectrumTick:(CADisplayLink *)link {
    (void)link;
    UIView *field = objc_getAssociatedObject(self.view, kField);
    if (!field || field.hidden) return;
    UIView *strip = objc_getAssociatedObject(field, &kSpectrumKey);
    if (!strip) return;
    if (YTMUMergedLyricsPresent(self.view)) { YTMUSetHidden(strip,YES); return; }
    float level = YTMUCurrentAudioLevel();
    // No level source / silence: hide outright. Resting flat bars are
    // indistinguishable from a dashed separator through the transport.
    if (level < 0.03f) { YTMUSetHidden(strip,YES); return; }
    YTMUSetHidden(strip,NO);
    YTMUSetAlpha(strip,MIN(1.0, 0.35 + level * 1.6));
    double pos = [g_activePlayer respondsToSelector:@selector(currentVideoMediaTime)] ? [g_activePlayer currentVideoMediaTime] : g_currentPlaybackTime;
    CGFloat W = CGRectGetWidth(strip.bounds), H = CGRectGetHeight(strip.bounds);
    NSUInteger n = strip.subviews.count;
    if (!n || W <= 0 || H <= 0) return;
    CGFloat slot = W / n;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (NSUInteger i = 0; i < n; i++) {
        CGFloat shape = .45 + .55 * fabs(sin(pos * 1.7 + i * 1.93));
        CGFloat h = 3 + (H - 3) * MIN(1.f, level * 1.4f) * shape;
        strip.subviews[i].frame = CGRectMake(i * slot + slot * .28, H - h, slot * .44, h);
    }
    [CATransaction commit];
}
%new
- (void)ytmu_footerLyrics:(UIButton *)s {
    (void)s;
    openLyricsFromViewController(self);
}
%new
- (void)ytmu_footerCast:(UIButton *)s {
    (void)s;
    UIView *host = nil;
    @try {
        id parent = [self valueForKey:@"parentViewController"];
        if (parent && [parent respondsToSelector:@selector(view)]) host = [parent valueForKey:@"view"];
    } @catch (NSException *e) { host = nil; }
    UIView *cast = YTMUFooterFindCast(host ?: self.view);
    if ([cast isKindOfClass:[UIControl class]]) [(UIControl *)cast sendActionsForControlEvents:UIControlEventTouchUpInside];
}
%new
- (void)ytmu_footerQueue:(UIButton *)s {
    (void)s;
    for (NSString *name in @[@"didTapQueueButton", @"showQueue", @"openQueue", @"presentQueue"]) {
        SEL sel = NSSelectorFromString(name);
        if ([self respondsToSelector:sel]) { YTMUFooterInvoke(self, sel); return; }
    }
}
%end

@interface YTMPlayerHeaderView:UIView@end
%hook YTMPlayerHeaderView
- (void)layoutSubviews{
    %orig;if(!PlayerV2()||CGRectGetWidth(self.bounds)<300)return;
    if(YTMUMergedLyricsPresent(self))return; // morph owns native chrome
    YTMUSetBg(self,UIColor.clearColor);self.opaque=NO;
    NSMutableArray*buttons=[NSMutableArray array];for(UIView*v in self.subviews)if(IsButton(v)&&!v.hidden&&CGRectGetWidth(v.bounds)>=30)[buttons addObject:v];
    for(UIView*v in buttons){ApplyCircle(v,.26);ApplyDrop(v,.20,8,3);}
    // Audio / Video stays one grouped glass switch when present: it is a
    // two-up control, so a pill is the right shape there, not a circle.
    for(UIView*v in self.subviews){NSString*n=NSStringFromClass(v.class);if([n containsString:@"Switch"]||[n containsString:@"Segment"]){ApplyGlass(v,v.bounds,MIN(23,CGRectGetHeight(v.bounds)/2),.26);}}
}
%end

@interface YTMPlayerCarouselCell:UICollectionViewCell@end
%hook YTMPlayerCarouselCell
- (void)prepareForReuse{%orig;if(YTMUMergedLyricsPresent(self))return;self.contentView.alpha=1;self.contentView.transform=CGAffineTransformIdentity;[self setNeedsLayout];}
- (void)didMoveToWindow{%orig;[self setNeedsLayout];if(self.window&&!YTMUMergedLyricsPresent(self))[self layoutIfNeeded];}
- (void)layoutSubviews{
    %orig;if(!PlayerV2()||CGRectGetWidth(self.bounds)<300)return;
    // Merged morph moves/hides the REAL cover in place; this hook's
    // distance scale/alpha/radius writes would overwrite the flight
    // every pass. Freeze until the merged view leaves, then the
    // rest pose below re-asserts itself on the next pass.
    if(YTMUMergedLyricsPresent(self))return;
    YTMUSetBg(self,UIColor.clearColor);YTMUSetBg(self.contentView,UIColor.clearColor);self.contentView.opaque=NO;self.clipsToBounds=NO;
    NSMutableArray*queue=[NSMutableArray arrayWithObject:self.contentView];
    while(queue.count){UIView*v=queue.firstObject;[queue removeObjectAtIndex:0];[queue addObjectsFromArray:v.subviews];if(IsArtwork(v)&&CGRectGetWidth(v.bounds)>=240&&CGRectGetHeight(v.bounds)>=240){BOOL morphing=[objc_getAssociatedObject(v,&kMorphingKey)boolValue];if(!morphing&&v.layer.cornerRadius!=12.)v.layer.cornerRadius=12.;if(v.layer.cornerCurve!=kCACornerCurveContinuous)v.layer.cornerCurve=kCACornerCurveContinuous;if(!v.layer.masksToBounds)v.layer.masksToBounds=YES;if(v.layer.borderWidth!=.8)v.layer.borderWidth=.8;{CGColorRef bc=[UIColor colorWithWhite:1 alpha:.22].CGColor;if(!v.layer.borderColor||!CGColorEqualToColor(v.layer.borderColor,bc))v.layer.borderColor=bc;}ApplyDrop(v.superview,.30,24,12);
        // AspectFit: the mount is wider than tall (428x388), so Fill
        // crops the square art top/bottom (538 screenshot). Fit shows
        // the whole square centered over the field, like the reference.
        if(((UIImageView*)v).contentMode!=UIViewContentModeScaleAspectFit)((UIImageView*)v).contentMode=UIViewContentModeScaleAspectFit;
        // The black base behind the card must wear the SAME radius, or its
        // own corners peek out past the artwork's clip and the card reads
        // as "image radius != base radius". cornerRadius rounds a layer's
        // background paint WITHOUT masksToBounds, so this must not set
        // clipping here -- the drop shadow lives on these views and a clip
        // would amputate it.
        for(UIView*base=v.superview;base&&base!=self.contentView&&base!=self;base=base.superview){if(base.layer.cornerRadius!=12.)base.layer.cornerRadius=12.;if(base.layer.cornerCurve!=kCACornerCurveContinuous)base.layer.cornerCurve=kCACornerCurveContinuous;}
        // Carousel depth: the centered page sits full-size, neighbours
        // shrink and dim as they leave center (Vitrine's cover rest).
        {
            UIView *cvw = self.superview;
            while (cvw && ![cvw isKindOfClass:[UICollectionView class]]) cvw = cvw.superview;
            CGFloat dist = 0;
            if (cvw) {
                UICollectionView *cv = (UICollectionView *)cvw;
                CGRect f = [cv convertRect:self.frame fromView:self.superview];
                CGFloat visMid = cv.contentOffset.x + CGRectGetWidth(cv.bounds) / 2;
                dist = MIN(1., fabs(CGRectGetMidX(f) - visMid) / MAX(1., CGRectGetWidth(cv.bounds) / 2));
            }
            CGFloat ar = CGRectGetWidth(v.bounds) / MAX(1., CGRectGetHeight(v.bounds));
            // Enter/disappear flight on the real artwork: do not
            // overwrite its transform/alpha with the rest pose.
            if (ar > .8 && ar < 1.25 && !morphing) {
                // Shrink harder than the old .06: at .06 the neighbour's
                // edge still peeked into the centered page during the
                // swipe (Build 503 screenshot 3's bright frame on the
                // left/top). .12 + stronger dim keeps only a hint of it.
                CGAffineTransform rest = CGAffineTransformMakeScale(1 - .12 * dist, 1 - .12 * dist);
                if(!CGAffineTransformEqualToTransform(v.transform,rest))v.transform = rest;
                YTMUSetAlpha(v,1 - .45 * dist);
            }
        }}}
}
%end

@interface YTMNowPlayingView:UIView@end
%hook YTMNowPlayingView
- (void)layoutSubviews{
    %orig;if(!PlayerV2())return;YTMUSetBg(self,UIColor.clearColor);self.opaque=NO;
    // Merged page up: freeze title/mic/volume/controls-frame writes.
    // The morph moves or has hidden the real title/transport; our
    // truncation, mic centring and volume-pill placement would fight
    // the flight and ghost through the close morph's clear backdrop.
    // Only our own pill + the mic bar (merged has its own volume +
    // Sing controls) are held invisible; alpha for the mic because
    // VocalSeparation's layout hook re-asserts hidden=NO every pass
    // (link order unknown), while nothing else writes its alpha.
    // Both restore on the first pass after the merged view leaves.
    if(YTMUMergedLyricsPresent(self)){
        UIView *pill=objc_getAssociatedObject(self,&kVolumeKey);
        YTMUSetHidden(pill,YES);
        for(UIView *v in self.subviews)
            if([NSStringFromClass(v.class) isEqualToString:@"YTMUVocalSeparationBar"])
                YTMUSetAlpha(v,0);
        return;
    }
    for(UIView*v in self.subviews){
        NSString *clsName=NSStringFromClass(v.class);
        if([clsName containsString:@"YTQTMButton"]||[clsName hasPrefix:@"YTQQ"])continue;
        if([v isKindOfClass:UILabel.class]){UILabel*l=(UILabel*)v;if(l.font.pointSize>=18&&!l.adjustsFontSizeToFitWidth){if(!(l.font.fontDescriptor.symbolicTraits&UIFontDescriptorTraitBold))l.font=[UIFont fontWithDescriptor:[l.font.fontDescriptor fontDescriptorWithSymbolicTraits:l.font.fontDescriptor.symbolicTraits|UIFontDescriptorTraitBold] size:l.font.pointSize];l.adjustsFontSizeToFitWidth=YES;if(l.minimumScaleFactor!=.75)l.minimumScaleFactor=.75;if(l.lineBreakMode!=NSLineBreakByTruncatingTail)l.lineBreakMode=NSLineBreakByTruncatingTail;}if(fabsf(l.layer.shadowOpacity-.28f)>.001f){l.layer.shadowColor=UIColor.blackColor.CGColor;l.layer.shadowOpacity=.28;l.layer.shadowRadius=4;l.layer.shadowOffset=CGSizeMake(0,1);}}
        if(IsButton(v)&&!v.hidden&&CGRectGetWidth(v.bounds)>=34){CGFloat r=MIN(20,CGRectGetHeight(v.bounds)/2);ApplyGlass(v,v.bounds,r,.24);}
        // The ACTION CHIP row (like / dislike / lyrics / comments / queue):
        // pill-shaped chips in this view get the song glass too -- the first
        // screenshot's circle wrapped the whole row and the chips stayed
        // stock dark grey while everything around them followed the cover.
        // The pill predicate (height in range, corner radius ~half height)
        // keeps plain icon buttons and labels out.
        if(!v.hidden&&CGRectGetHeight(v.bounds)>=30&&CGRectGetHeight(v.bounds)<=50){
            CGFloat cr=v.layer.cornerRadius; CGFloat h=CGRectGetHeight(v.bounds);
            // Guard, not decoration: v may already BE a glass view (recursing
            // into one would build glass-on-glass), and the LYRICS chip is
            // styled by DynamicArtworkThemeV2's YTMUStyleLyricsEntries on this
            // same view -- that hook sets the chip's backgroundColor itself,
            // so glassing it here too only sets the two passes fighting over
            // one background (clear vs song fill) every layout.
            BOOL lyricChip=(v.tag==9777||v.tag==9778||objc_getAssociatedObject(v,@selector(ytmu_isLyricsButton))!=nil);
            if(cr>=h*0.44&&![v isKindOfClass:UIVisualEffectView.class]&&!lyricChip){
                UIVisualEffectView*g=Glass(v,UIBlurEffectStyleSystemChromeMaterialDark);
                YTMUSetHidden(g,NO);YTMUSetFrame(g,v.bounds);if(g.layer.cornerRadius!=h/2)g.layer.cornerRadius=h/2;if(g.layer.cornerCurve!=kCACornerCurveContinuous)g.layer.cornerCurve=kCACornerCurveContinuous;
                YTMUSetBg(g.contentView,UIColor.clearColor);
                {CGColorRef bc=[UIColor colorWithWhite:1 alpha:.24].CGColor;if(!g.layer.borderColor||!CGColorEqualToColor(g.layer.borderColor,bc))g.layer.borderColor=bc;}if(g.layer.borderWidth!=.6)g.layer.borderWidth=.6;
                // the glass sits AT index 0 (behind YT's own pill paint);
                // behind an OPAQUE stock background it is invisible, so
                // clear the host's own fill and let the glass carry it.
                YTMUSetBg(v,UIColor.clearColor);YTMUSetLayerBg(v.layer,UIColor.clearColor.CGColor);
                if(v.subviews.firstObject!=g)[v sendSubviewToBack:g];
            }
        }
    }
    // Title + Sing mic. Root cause of the broken marquee (video
    // f001-f023): the native title is a marquee with TWO label copies
    // scrolling through a full-width container, and the mic bar
    // (44pt, top-right, added by VocalSeparation) sits on top of the
    // container's right end. The old clamp only fired when the title
    // label was a DIRECT subview of this strip -- it never is, it
    // lives inside the marquee container -- so nothing reserved the
    // mic's width and both copies scrolled under it.
    // Fix: one copy, truncated. Hide every duplicate copy, kill the
    // marquee animations on the copies and their title-only
    // ancestors, reset the primary copy to the title row's left edge
    // with a width that stops 10pt short of the mic (or the strip's
    // right margin when the mic is hidden/expanded), tail-truncate
    // with the existing shrink-to-fit floor, and clip+shrink a
    // title-only container to the same limit so even a timer-driven
    // marquee cannot paint under the mic between layout passes.
    // The mic handle keeps the header buttons' glass circle + bare
    // white mic glyph, centred on the title line via transform
    // (frame writes would fight the bar's own layout hook; the
    // centre is transform-invariant, expanded panel clears it).
    {
        UIView *micBar = nil;
        for (UIView *v in self.subviews)
            if ([NSStringFromClass(v.class) isEqualToString:@"YTMUVocalSeparationBar"]) { micBar = v; break; }
        BOOL micVisible = micBar && !micBar.hidden &&
            CGRectGetHeight(micBar.bounds) <= 50 &&
            CGRectGetWidth(self.bounds) >= 300;
        if (micBar) YTMUSetAlpha(micBar,1); // merged freeze held it at 0
        // Title copies: largest type in the strip, same text/size/row.
        // Hidden copies still count -- we hid the duplicates, and YT
        // may hide either copy; excluding hidden labels would lose
        // the group on the next pass and un-truncate the title.
        NSMutableArray<UILabel *> *copies = [NSMutableArray array];
        if (CGRectGetWidth(self.bounds) >= 300) {
            NSMutableArray *tstack = [NSMutableArray arrayWithObject:self];
            NSInteger tvisits = 0;
            UILabel *seed = nil; CGFloat seedY = 0;
            NSMutableArray<UILabel *> *cands = [NSMutableArray array];
            while (tstack.count && tvisits++ < 2000) {
                UIView *u = tstack.lastObject; [tstack removeLastObject];
                if (u == micBar) continue;
                if ([u isKindOfClass:[UILabel class]]) {
                    UILabel *l = (UILabel *)u;
                    if (l.text.length && l.font.pointSize >= 16 &&
                        CGRectGetWidth(l.bounds) >= 48 &&
                        CGRectGetHeight(l.bounds) <= 48) {
                        [cands addObject:l];
                        CGFloat y = CGRectGetMinY([l convertRect:l.bounds toView:self]);
                        if (!seed || l.font.pointSize > seed.font.pointSize ||
                            (l.font.pointSize == seed.font.pointSize && y < seedY)) {
                            seed = l; seedY = y;
                        }
                    }
                }
                [tstack addObjectsFromArray:u.subviews];
            }
            if (seed) {
                for (UILabel *l in cands) {
                    CGFloat y = CGRectGetMinY([l convertRect:l.bounds toView:self]);
                    if ([l.text isEqualToString:seed.text] &&
                        fabs(l.font.pointSize - seed.font.pointSize) <= .5 &&
                        fabs(y - seedY) <= 4)
                        [copies addObject:l];
                }
            }
        }
        UILabel *title = nil;
        if (copies.count) {
            // Primary = leftmost copy; identity does not matter, its
            // frame is reset to the row's left edge below.
            title = copies.firstObject;
            CGFloat titleX = CGRectGetMinX([title convertRect:title.bounds toView:self]);
            for (UILabel *l in copies) {
                CGFloat x = CGRectGetMinX([l convertRect:l.bounds toView:self]);
                if (x < titleX) { title = l; titleX = x; }
            }
            UIView *container = title.superview;
            CGFloat limit = micVisible
                ? CGRectGetMinX(micBar.frame) - 10
                : CGRectGetWidth(self.bounds) - 16;
            if (limit > 96) {
                for (UILabel *l in copies) {
                    [l.layer removeAllAnimations];
                    // Alpha as well as hidden: YT's marquee restart
                    // unhides its copies between our layout passes,
                    // which resurrected the duplicate (video 0-1.7s
                    // doubled title); it does not reset alpha.
                    if (l != title) { YTMUSetHidden(l,YES); YTMUSetAlpha(l,0); }
                    else YTMUSetAlpha(l,1);
                }
                // Marquee animation may live on a title-only ancestor
                // (container transform/center). Kill it there too;
                // a taller ancestor also carries the artist row, so
                // its animations are not ours to kill.
                for (UIView *a = container; a && a != self; a = a.superview) {
                    if (CGRectGetHeight(a.bounds) > 50) break;
                    [a.layer removeAllAnimations];
                    if (a.superview == self) break;
                }
                // Reset marquee transforms BEFORE measuring, or the
                // converted rects bake in the scroll offset and the
                // reset afterwards shifts the title by that offset.
                if (!CGAffineTransformIsIdentity(title.transform))
                    title.transform = CGAffineTransformIdentity;
                if (container && container != self &&
                    CGRectGetHeight(container.bounds) <= 50 &&
                    !CGAffineTransformIsIdentity(container.transform) &&
                    container.transform.b == 0 && container.transform.c == 0)
                    container.transform = CGAffineTransformIdentity;
                CGRect tr = [title convertRect:title.bounds toView:self];
                CGRect cr = container && container != self
                    ? [container convertRect:container.bounds toView:self] : self.bounds;
                CGFloat left = MAX(CGRectGetMinX(cr), 16);
                if (left > CGRectGetWidth(self.bounds) / 2) left = 16;
                if (limit > left + 80) {
                    YTMUSetHidden(title,NO);
                    if (title.numberOfLines != 1) title.numberOfLines = 1;
                    if (title.lineBreakMode != NSLineBreakByTruncatingTail)
                        title.lineBreakMode = NSLineBreakByTruncatingTail;
                    if (!title.adjustsFontSizeToFitWidth)
                        title.adjustsFontSizeToFitWidth = YES;
                    if (title.minimumScaleFactor != .75)
                        title.minimumScaleFactor = .75;
                    if (title.textAlignment != NSTextAlignmentLeft)
                        title.textAlignment = NSTextAlignmentLeft;
                    CGRect want = CGRectMake(left, CGRectGetMinY(tr),
                                             limit - left, CGRectGetHeight(tr));
                    if (container) {
                        CGRect wantInContainer = [self convertRect:want toView:container];
                        YTMUSetFrame(title,wantInContainer);
                    }
                    // Clip a title-only container at the same limit:
                    // the reserved mic width holds even if YT
                    // re-frames the copies inside it between our
                    // layout passes. Expand back when the mic goes
                    // away, or the clip would keep the old limit.
                    if (container && container != self &&
                        CGRectGetHeight(container.bounds) <= 50 &&
                        fabs(CGRectGetMaxX(cr) - limit) > .5) {
                        if (!container.clipsToBounds) container.clipsToBounds = YES;
                        CGRect wantContainer = CGRectMake(CGRectGetMinX(cr),
                            CGRectGetMinY(cr), limit - CGRectGetMinX(cr),
                            CGRectGetHeight(cr));
                        if (container.superview)
                            YTMUSetFrame(container,
                                [self convertRect:wantContainer
                                           toView:container.superview]);
                    }
                }
            }
        }
        // The marquee can start (or restart on a song change) after
        // the last layout pass of this strip -- layer animations do
        // not dirty layout -- leaving both copies scrolling until
        // something else forces a pass (the morph did, which is why
        // the title was single again after closing lyrics). One
        // deferred re-check per title text: if a duplicate is
        // visible then, relayout once and the clamp above lands.
        if (CGRectGetWidth(self.bounds) >= 300) {
            NSString *seen = objc_getAssociatedObject(self, &kTitleRetryKey);
            NSString *nowText = title ? title.text : @"<none>";
            if (![seen isEqualToString:nowText]) {
                objc_setAssociatedObject(self, &kTitleRetryKey,
                    nowText, OBJC_ASSOCIATION_COPY_NONATOMIC);
                __weak UIView *weakSelf = self;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(0.6 * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                        UIView *s = weakSelf;
                        if (s && s.window &&
                            !YTMUMergedLyricsPresent(s))
                            [s setNeedsLayout];
                    });
            }
        }
        if (micBar && !micBar.hidden && CGRectGetWidth(self.bounds) >= 300) {
            UIButton *handle = nil;
            for (UIView *v in micBar.subviews)
                if ([v isKindOfClass:[UIButton class]]) { handle = (UIButton *)v; break; }
            if (handle) {
                YTMUSetBg(handle,UIColor.clearColor);
                if (handle.layer.borderWidth != .7) handle.layer.borderWidth = .7;
                {CGColorRef bc=[UIColor colorWithWhite:1 alpha:.26].CGColor;
                 if(!handle.layer.borderColor||!CGColorEqualToColor(handle.layer.borderColor,bc))
                     handle.layer.borderColor=bc;}
                ApplyDrop(handle,.20,8,3);
                if (handle.tintColor != UIColor.whiteColor)
                    handle.tintColor = UIColor.whiteColor;
                if (handle.tag != 7364) {
                    handle.tag = 7364; // pending/done marker, set before defer
                    __weak UIButton *weakHandle = handle;
                    dispatch_async(dispatch_get_main_queue(),^{
                        UIButton *h = weakHandle; if (!h) return;
                        static UIImage *micImg;
                        static dispatch_once_t micOnce;
                        dispatch_once(&micOnce,^{
                            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithFont:[UIFont systemFontOfSize:20 weight:UIFontWeightSemibold]];
                            micImg = [[UIImage systemImageNamed:@"mic" withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
                        });
                        if (micImg && h.currentImage != micImg)
                            [h setImage:micImg forState:UIControlStateNormal];
                    });
                }
                ApplyCircle(handle, .26);
            }
            if (CGRectGetHeight(micBar.bounds) > 50) {
                if (!CGAffineTransformIsIdentity(micBar.transform))
                    micBar.transform = CGAffineTransformIdentity;
            } else if (title) {
                CGRect tr = [title convertRect:title.bounds toView:self];
                CGFloat dy = CGRectGetMidY(tr) - micBar.center.y;
                if (fabs(dy) <= 40) {
                    CGAffineTransform t = CGAffineTransformMakeTranslation(0, dy);
                    if (!CGAffineTransformEqualToTransform(micBar.transform,t))
                        micBar.transform = t;
                }
            }
            if(self.subviews.lastObject!=micBar)[self bringSubviewToFront:micBar];
        }
    }
    // Volume row (Vitrine): a glass pill holding the system volume slider
    // between the scrubber and the controls. Self-guarding: it appears only
    // when the real frames leave room -- in the existing gap, or by
    // borrowing 34pt below the controls when the view under them allows.
    // Anchors missing or no room either way: it stays hidden, layout untouched.
    {
        UIView *timeC = nil, *controls = nil;
        UIView *pill = objc_getAssociatedObject(self, &kVolumeKey);
        NSMutableArray *stack = [NSMutableArray arrayWithObject:self];
        CGFloat belowTop = CGRectGetHeight(self.bounds);
        while (stack.count) {
            UIView *u = stack.lastObject;
            [stack removeLastObject];
            if (u != pill) {
                NSString *n = NSStringFromClass(u.class);
                if (!timeC && [n containsString:@"TimeControl"]) timeC = u;
                if (!controls && [n containsString:@"PlayerControls"]) controls = u;
            }
            [stack addObjectsFromArray:u.subviews];
        }
        if (timeC && controls) {
            if (!pill) {
                pill = [[UIView alloc] init];
                pill.userInteractionEnabled = YES;
                UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
                glass.tag = 8578;
                glass.layer.cornerRadius = 15;
                glass.layer.cornerCurve = kCACornerCurveContinuous;
                glass.layer.borderWidth = .6;
                glass.layer.borderColor = [UIColor colorWithWhite:1 alpha:.24].CGColor;
                glass.clipsToBounds = YES;
                glass.userInteractionEnabled = NO;
                [pill addSubview:glass];
                MPVolumeView *vol = [[MPVolumeView alloc] init];
                vol.tag = 8579;
                vol.showsVolumeSlider = YES;
                vol.showsRouteButton = NO;
                for (UIView *sv in vol.subviews) {
                    if ([sv isKindOfClass:[UISlider class]]) {
                        UISlider *sl = (UISlider *)sv;
                        sl.minimumTrackTintColor = [UIColor colorWithWhite:1 alpha:.85];
                        sl.maximumTrackTintColor = [UIColor colorWithWhite:1 alpha:.35];
                    }
                }
                [pill addSubview:vol];
                objc_setAssociatedObject(self, &kVolumeKey, pill, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                [self addSubview:pill];
            }
            CGRect tf = [timeC convertRect:timeC.bounds toView:self];
            CGRect cf = [controls convertRect:controls.bounds toView:self];
            // Seek/transport spacing: the pause glyph's top edge touched
            // the time row (audit F7/F8). Enforce a minimum 8pt gap by
            // nudging the controls down, capped so a mid-animation frame
            // cannot shove the row into the footer; a larger native gap
            // is left alone (the volume pill below may use it).
            if (CGRectGetWidth(self.bounds) >= 300 && !timeC.hidden && !controls.hidden) {
                CGFloat need = CGRectGetMaxY(tf) + 8 - CGRectGetMinY(cf);
                if (need > 0.5 && need <= 16) {
                    CGRect f = controls.frame; f.origin.y += need; YTMUSetFrame(controls,f);
                    cf = [controls convertRect:controls.bounds toView:self];
                }
            }
            // Free space directly under the controls, from the real layout.
            NSMutableArray *stack2 = [NSMutableArray arrayWithObject:self];
            while (stack2.count) {
                UIView *u = stack2.lastObject;
                [stack2 removeLastObject];
                if (u != pill && u != controls && u != timeC && CGRectGetWidth(u.bounds) > 150) {
                    CGRect rf = [u convertRect:u.bounds toView:self];
                    if (CGRectGetMinY(rf) >= CGRectGetMaxY(cf) - 1 && CGRectGetMinY(rf) < belowTop) belowTop = CGRectGetMinY(rf);
                }
                [stack2 addObjectsFromArray:u.subviews];
            }
            CGFloat rowH = 34;
            CGFloat gap = CGRectGetMinY(cf) - CGRectGetMaxY(tf);
            BOOL place = NO;
            CGFloat y = 0;
            if (gap >= rowH + 8) {
                y = CGRectGetMaxY(tf) + 4;
                place = YES;
            } else if (belowTop - CGRectGetMaxY(cf) >= rowH + 8) {
                CGRect f = controls.frame;
                f.origin.y += rowH;
                YTMUSetFrame(controls,f);
                y = CGRectGetMinY(cf) + 4;
                place = YES;
            }
            YTMUSetHidden(pill,!place);
            if (place) {
                YTMUSetFrame(pill,CGRectMake(CGRectGetMinX(tf), y, CGRectGetWidth(tf), 30));
                UIView *glass = [pill viewWithTag:8578];
                UIView *vol = [pill viewWithTag:8579];
                if (glass) YTMUSetFrame(glass,pill.bounds);
                if (vol) YTMUSetFrame(vol,CGRectInset(pill.bounds, 10, 2));
                if(self.subviews.lastObject!=pill)[self bringSubviewToFront:pill];
            }
        } else if (pill) {
            YTMUSetHidden(pill,YES);
        }
    }
}
%end

@interface YTMPlayerControlsView:UIView@end
%hook YTMPlayerControlsView
- (void)layoutSubviews{
    %orig;if(!PlayerV2())return;YTMUSetBg(self,UIColor.clearColor);
    // This pass is the ONLY role assignment (see YTMUTransportRole): it
    // sees the whole row, so play/prev/next are picked by position and
    // class, never by a lone button's size or label. No width gate on
    // assignment -- the narrower video-overlay controls need roles too;
    // only the centre-line alignment below is portrait-row cosmetics.
    NSMutableArray<UIView *> *btns = [NSMutableArray array];
    for (UIView *v in self.subviews) { if (!IsButton(v) || v.hidden || CGRectGetWidth(v.bounds) < 34) continue; [btns addObject:v]; }
    if (btns.count < 3) return;
    [btns sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) { return a.center.x < b.center.x ? NSOrderedAscending : a.center.x > b.center.x ? NSOrderedDescending : NSOrderedSame; }];
    // Play: the floating button when present (that class IS the play
    // button in this row), else the largest non-aux button (72pt centre
    // vs 56pt siblings in the sheet controls, 56 vs 40 in the video
    // overlay), ties broken by the play/pause label. Aux (shuffle/
    // repeat) is excluded up front -- their labels contain "play".
    UIView *playBtn = nil;
    Class floatingCls = NSClassFromString(@"MDCFloatingButton");
    if (floatingCls) {
        // Largest floating candidate, ties toward the row centre: if
        // shuffle/repeat ever wear the floating class too, the first
        // one in x order is an edge button, not play.
        CGFloat bestD = -1, bestOff = CGFLOAT_MAX, midX = CGRectGetMidX(self.bounds);
        for (UIView *v in btns) {
            if (YTMUIsAuxTransport(v) || ![v isKindOfClass:floatingCls]) continue;
            CGFloat d = MIN(CGRectGetWidth(v.bounds), CGRectGetHeight(v.bounds));
            CGFloat off = fabs(v.center.x - midX);
            if (d > bestD || (d == bestD && off < bestOff)) { bestD = d; bestOff = off; playBtn = v; }
        }
    }
    if (!playBtn) {
        CGFloat playSize = -1;
        for (UIView *v in btns) {
            if (YTMUIsAuxTransport(v)) continue;
            CGFloat d = MIN(CGRectGetWidth(v.bounds), CGRectGetHeight(v.bounds));
            if (d > playSize || (d == playSize && playBtn && IsPlay(v) && !IsPlay(playBtn))) { playSize = d; playBtn = v; }
        }
    }
    if (!playBtn) return;
    // Prev/next: the controls view's own properties when they point at
    // row buttons (Headers/YTMPlayerControlsView.h), else play's
    // immediate non-aux neighbours. Either way shuffle/repeat at the
    // ends can never be drafted as prev/next or play.
    UIView *prevBtn = nil, *nextBtn = nil;
    @try {
        id pv = [self valueForKey:@"prevButton"];
        if ([pv isKindOfClass:[UIView class]] && [btns containsObject:pv] && pv != playBtn && !YTMUIsAuxTransport(pv)) prevBtn = pv;
        id nv = [self valueForKey:@"nextButton"];
        if ([nv isKindOfClass:[UIView class]] && [btns containsObject:nv] && nv != playBtn && !YTMUIsAuxTransport(nv)) nextBtn = nv;
    } @catch (NSException *e) { prevBtn = nil; nextBtn = nil; }
    if (!prevBtn || !nextBtn) {
        NSUInteger pi = [btns indexOfObject:playBtn];
        if (!prevBtn) for (NSInteger i = (NSInteger)pi - 1; i >= 0; i--) {
            if (!YTMUIsAuxTransport(btns[i])) { prevBtn = btns[i]; break; }
        }
        if (!nextBtn) for (NSUInteger i = pi + 1; i < btns.count; i++) {
            if (!YTMUIsAuxTransport(btns[i])) { nextBtn = btns[i]; break; }
        }
    }
    // Merged up: the real transport row is being moved or is hidden
    // for the swap; centre-line frame nudges would fight the morph.
    // Roles + bare white glyphs are still maintained below so the
    // row is correct at the swap frame it reappears.
    BOOL alignRow = CGRectGetWidth(self.bounds) >= 300 &&
        !YTMUMergedLyricsPresent(self);
    for (UIView *v in btns) {
        YTMUTransportRole role = (v == playBtn) ? YTMUTransportRolePlay
            : (v == prevBtn) ? YTMUTransportRolePrev
            : (v == nextBtn) ? YTMUTransportRoleNext
            : YTMUTransportRoleAux;
        if (YTMUStoredRole(v) != role)
            objc_setAssociatedObject(v, &kTransportRoleKey, @(role), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // One centre line for the row: glyphs centre in their own
        // bounds, so a taller/shorter sibling reads as floating unless
        // the centres agree. Small deltas only -- a big one is YT
        // mid-animation, not misalignment, and frames (hit areas)
        // otherwise stay YT's.
        if (alignRow && v != playBtn) {
            CGFloat dy = playBtn.center.y - v.center.y;
            if (fabs(dy) > 0.5 && fabs(dy) <= 14) {
                CGRect f = v.frame; f.origin.y += dy; YTMUSetFrame(v,f);
            }
        }
        ApplyDrop(v, role == YTMUTransportRolePlay ? .30 : .10,
                     role == YTMUTransportRolePlay ? 15 : 5,
                     role == YTMUTransportRolePlay ? 6 : 2);
        YTMUBareTransport(v, role);
    }
}
%end

// The button-level half of bare transport. MDCButton (prev/next, per
// Headers/YTMPlayerControlsView.h) and its floating subclass (play)
// repaint circle fill, scheme ink and stock glyph inside their own
// layoutSubviews, after the controls view's pass -- which is why the
// white pause disc and teal skips survived the superview styling.
// Re-apply after %orig, scoped strictly to the player controls subtree
// so mini-player/header MDCButtons keep their own styling. These hooks
// NEVER guess a role from size or from a "play" substring (the
// five-glyph bug): they replay the controls view's stored role. Before
// the first row pass, only unambiguous signals are honoured -- aux
// class/label, an explicit previous/next label, the floating class --
// and anything else keeps its stock glyph until the row pass lands.
%hook MDCButton
- (void)layoutSubviews{
    %orig;
    if(!PlayerV2()||!YTMUInPlayerControls((UIView *)self))return;
    UIView *v=(UIView *)self;
    YTMUTransportRole role=YTMUStoredRole(v);
    if(role==YTMUTransportRoleUnknown){
        NSString *label=YTMUTransportLabel(v);
        if(YTMUIsAuxTransport(v))role=YTMUTransportRoleAux;
        else if([label containsString:@"next"]||[label containsString:@"下一"])role=YTMUTransportRoleNext;
        else if([label containsString:@"previous"]||[label containsString:@"prev"]||[label containsString:@"上一"])role=YTMUTransportRolePrev;
    }
    YTMUBareTransport(v,role);
}
%end
%hook MDCFloatingButton
- (void)layoutSubviews{
    %orig;
    if(!PlayerV2()||!YTMUInPlayerControls((UIView *)self))return;
    UIView *v=(UIView *)self;
    // Stored role wins: if the row pass called this button aux, it is
    // shuffle/repeat wearing the floating class, not play. Floating is
    // only the pre-first-row-pass default.
    YTMUTransportRole role=YTMUStoredRole(v);
    if(role==YTMUTransportRoleUnknown)
        role=YTMUIsAuxTransport(v)?YTMUTransportRoleAux:YTMUTransportRolePlay;
    YTMUBareTransport(v,role);
}
%end

@interface YTMTimeControl:UIView@end
%hook YTMTimeControl
- (void)layoutSubviews{
    %orig;if(!PlayerV2()||CGRectGetWidth(self.bounds)<200)return;
    if(YTMUMergedLyricsPresent(self))return; // morph owns seek/times
    YTMUSetBg(self,UIColor.clearColor);if(self.layer.cornerCurve!=kCACornerCurveContinuous)self.layer.cornerCurve=kCACornerCurveContinuous;
    UIView *scrub=nil;
    NSMutableArray<UILabel *> *times=[NSMutableArray array];
    NSMutableArray *stack=[NSMutableArray arrayWithObject:self];
    NSInteger visits=0;
    while(stack.count&&visits++<2000){
        UIView *u=stack.lastObject;[stack removeLastObject];
        NSString *n=NSStringFromClass(u.class);
        if(u!=self&&([n containsString:@"Slider"]||[n containsString:@"Scrubber"])){
            if(!scrub)scrub=u;
            {CGFloat cr=MIN(3,CGRectGetHeight(u.bounds)/2);if(u.layer.cornerRadius!=cr)u.layer.cornerRadius=cr;}
            if(u.layer.cornerCurve!=kCACornerCurveContinuous)u.layer.cornerCurve=kCACornerCurveContinuous;
            continue;   // time labels are siblings of the bar, not in it
        }
        if([u isKindOfClass:[UILabel class]]&&!u.hidden){
            UILabel *l=(UILabel *)u;
            // Time-shaped text only ("0:25", "-3:02", "1:02:03"): a
            // chapter/title label in this subtree must not be drafted
            // as a time and reframed.
            unichar c0=l.text.length?[l.text characterAtIndex:0]:0;
            unichar c1=l.text.length>1?[l.text characterAtIndex:1]:0;
            if(l.text.length>=4&&[l.text rangeOfString:@":"].location!=NSNotFound&&
               ([[NSCharacterSet decimalDigitCharacterSet] characterIsMember:c0]||
                (c0=='-'&&[[NSCharacterSet decimalDigitCharacterSet] characterIsMember:c1])))
                [times addObject:l];
        }
        [stack addObjectsFromArray:u.subviews];
    }
    if(times.count<2)return;
    [times sortUsingComparator:^NSComparisonResult(UILabel *a,UILabel *b){
        CGFloat ax=CGRectGetMidX([a convertRect:a.bounds toView:self]);
        CGFloat bx=CGRectGetMidX([b convertRect:b.bounds toView:self]);
        return ax<bx?NSOrderedAscending:ax>bx?NSOrderedDescending:NSOrderedSame;
    }];
    UILabel *elapsed=times.firstObject,*total=times.lastObject;
    if(elapsed==total)return;
    // Track extent in this view's coordinates; without a scrubber the
    // labels align to this view's own edges.
    CGRect track=scrub?[scrub convertRect:scrub.bounds toView:self]:self.bounds;
    // The track inside the scrubber is inset from the scrubber's frame
    // (the wrap the knob rides); prefer the widest thin child as the
    // real track so the times line up with the bar, not its container.
    if(scrub){
        CGFloat bestW=0;
        for(UIView *wrap in scrub.subviews){
            if([wrap isKindOfClass:[UIImageView class]])continue;
            if(CGRectGetHeight(wrap.bounds)>8||CGRectGetWidth(wrap.frame)<100)continue;
            if(CGRectGetWidth(wrap.frame)>bestW){
                bestW=CGRectGetWidth(wrap.frame);
                track=[wrap convertRect:wrap.bounds toView:self];
            }
        }
    }
    for(UILabel *l in @[elapsed,total]){
        // Tabular digits: proportional figures made the total time
        // jitter sideways every second and never quite right-align.
        if(l.font.pointSize>0 &&
           !(l.font.fontDescriptor.symbolicTraits&UIFontDescriptorTraitMonoSpace))
            l.font=[UIFont monospacedDigitSystemFontOfSize:l.font.pointSize weight:UIFontWeightRegular];
        if(l.adjustsFontSizeToFitWidth)l.adjustsFontSizeToFitWidth=NO;
    }
    if(elapsed.textAlignment!=NSTextAlignmentLeft)elapsed.textAlignment=NSTextAlignmentLeft;
    if(total.textAlignment!=NSTextAlignmentRight)total.textAlignment=NSTextAlignmentRight;
    {UIColor *c=[UIColor colorWithWhite:1 alpha:.90];if(![elapsed.textColor isEqual:c])elapsed.textColor=c;}
    {UIColor *c=[UIColor colorWithWhite:1 alpha:.55];if(![total.textColor isEqual:c])total.textColor=c;}
    // Same width, same centre line, outer edges flush with the track:
    // elapsed's left edge on the track start, total's right edge on
    // the track end (the total used to sit inset from the bar's end).
    // Frame writes are in each label's superview coordinates, so the
    // desired rect (this view's coords) is converted per label.
    CGFloat w=MAX(MAX(CGRectGetWidth(elapsed.bounds),CGRectGetWidth(total.bounds)),44);
    CGFloat cy=CGRectGetMidY([elapsed convertRect:elapsed.bounds toView:self]);
    CGFloat h=MAX(CGRectGetHeight(elapsed.bounds),CGRectGetHeight(total.bounds));
    CGRect er=CGRectMake(CGRectGetMinX(track),cy-h/2,w,h);
    CGRect tr=CGRectMake(CGRectGetMaxX(track)-w,cy-h/2,w,h);
    if(elapsed.superview)YTMUSetFrame(elapsed,[self convertRect:er toView:elapsed.superview]);
    if(total.superview)YTMUSetFrame(total,[self convertRect:tr toView:total.superview]);
}
%end

// NO RECOLOR: the song accent on the seek bar was reviewed out the same way
// the mini bar's was ("don't make it change color"); YT's own fill/track
// colors stand, and this hook no longer touches any backgroundColor. What the
// hook STILL owns:
//
// THE 1-STEP-PER-SECOND BAR: YT writes the elapsed fill from
// didReceivePlaybackPositionTime, which fires about once per second, so the
// fill JUMPS a second at a time. The player clock itself is continuous while
// playing (and frozen while paused -- the same source the lyrics tick reads),
// so a per-frame CADisplayLink reads it and moves the fill itself. The song
// duration is never asked for: it falls out of YT's own fill write
// (elapsed / fillRatio), cached and refreshed whenever a fill we did not write
// is seen -- which is exactly YT's ~1s pulse, a seek, or a new song. Only
// FRAMES are written here, never colors.
static char kScrubLinkKey;
static char kScrubStateKey;
// The drag knob the report asked for ("no knob, can't tell it's draggable"):
// one injected circle per scrubber, kept on top, its center riding the ELAPSED
// fill's leading edge -- the same quantity the interpolator already computes,
// so the knob costs nothing extra to track. The stock thumb plate is a
// 96x96 hidden singleton this hook deliberately does not touch; ours is
// visible chrome sized against the 2-4pt bar (10pt, the merged
// page's kYTMUSeekKnobSize), not against YT's plate.
static char kScrubKnobKey;
static void YTMUApplyScrubKnob(UIView *scrub, CGPoint center) {
    UIView *knob = objc_getAssociatedObject(scrub, &kScrubKnobKey);
    if (!knob) {
        knob = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10.0, 10.0)];
        knob.layer.cornerRadius = 5.0;
        knob.layer.cornerCurve = kCACornerCurveContinuous;
        knob.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.95];
        knob.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.25].CGColor;
        knob.layer.borderWidth = 0.5;
        knob.layer.shadowColor = UIColor.blackColor.CGColor;
        knob.layer.shadowOpacity = 0.25;
        knob.layer.shadowRadius = 3.0;
        knob.layer.shadowOffset = CGSizeMake(0, 1);
        knob.userInteractionEnabled = NO;   // scrubbing stays YT's gesture
        [scrub addSubview:knob];
        objc_setAssociatedObject(scrub, &kScrubKnobKey, knob, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (knob.hidden) { YTMUSetHidden(knob,NO); if(scrub.subviews.lastObject!=knob)[scrub bringSubviewToFront:knob]; }
    if (fabs(center.x - knob.center.x) < 0.25 && fabs(center.y - knob.center.y) < 0.25) return;
    knob.center = center;
}
static BOOL YTMUInMiniPlayer(UIView *v) {
    for (UIView *u = v; u; u = u.superview) {
        if ([NSStringFromClass(u.class) isEqualToString:@"YTMMiniPlayerView"]) return YES;
    }
    return NO;
}
// Attached once per scrubber instance; (60, rate, rate) honors the 60/120
// preference live on each tick re-read.
static void YTMUAttachScrubberLink(UIView *scrub) {
    CADisplayLink *link = objc_getAssociatedObject(scrub, &kScrubLinkKey);
    if (!link) {
        link = [CADisplayLink displayLinkWithTarget:scrub
                                           selector:@selector(ytmu_scrubTick:)];
        [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
        objc_setAssociatedObject(scrub, &kScrubLinkKey, link, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (@available(iOS 15.0, *)) {
        NSInteger rate = YTMUAnimFrameRate();
        link.preferredFrameRateRange = CAFrameRateRangeMake(60, rate, rate);
    }
}

@interface YTMStoryboardScrubber:UIView@end
%hook YTMStoryboardScrubber
- (void)layoutSubviews{
    %orig;
    if(!PlayerV2())return;
    if(CGRectGetHeight(self.bounds)<2.0||CGRectGetWidth(self.bounds)<100.0)return;
    // The mini bar's raised line is styled by MiniPlayerLiquidGlassV3 and must
    // stay stock-colored (the song accent there was a complaint) -- excluded
    // as a SUBTREE so this hook gives it neither the link nor the knob.
    if(YTMUInMiniPlayer(self))return;
    YTMUAttachScrubberLink(self);
}
%new
- (void)ytmu_scrubTick:(CADisplayLink *)link {
    (void)link;
    // Merged up: do not write the native fill/knob every frame --
    // the morph owns the seek row and the merged page has its own.
    // Resumes on detach; YT's ~1s pulse re-derives the duration.
    if (YTMUMergedLyricsPresent(self)) {
        YTMUSetHidden(objc_getAssociatedObject(self,&kScrubKnobKey),YES);
        return;
    }
    double elapsed = 0.0;
    if (g_activePlayer) {
        if ([g_activePlayer respondsToSelector:@selector(currentVideoMediaTime)]) {
            elapsed = [g_activePlayer currentVideoMediaTime];
        } else if ([g_activePlayer respondsToSelector:@selector(currentMediaTime)]) {
            elapsed = [g_activePlayer currentMediaTime];
        }
    }
    // No early return on elapsed == 0: that left the knob parked at the
    // previous song's position (the detached white dot) for the whole
    // first second and whenever paused at the start. YT's own fill
    // geometry is always a valid knob position, duration or not.
    NSMutableDictionary *state = objc_getAssociatedObject(self, &kScrubStateKey);
    if (!state) {
        state = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(self, &kScrubStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    double lastRaw = [state[@"raw"] doubleValue];
    double lastWritten = [state[@"written"] doubleValue];
    BOOL rebase = NO;
    if (fabs(elapsed - lastRaw) > 1.5) rebase = YES;  // seek or song change
    state[@"raw"] = @(elapsed);
    CGPoint knobCenter = CGPointZero;
    CGFloat knobTrackMinX = 0, knobTrackMaxX = 0, knobTrackW = 0;
    BOOL knobFound = NO;
    for (UIView *wrap in self.subviews) {
        if ([wrap isKindOfClass:UIImageView.class]) continue;
        CGFloat trackW = CGRectGetWidth(wrap.frame);
        if (CGRectGetHeight(wrap.bounds) > 8.0 || trackW < 100.0) continue;
        for (UIView *fill in wrap.subviews) {
            if ([fill isKindOfClass:UIImageView.class]) continue;
            CGFloat th = CGRectGetHeight(fill.bounds);
            if (th < 0.5 || th > 10.0) continue;
            CGFloat fx = CGRectGetMinX(fill.frame);
            if (fx > 0.5) continue;                 // the trailing filler, not the elapsed bar
            CGFloat fw = CGRectGetWidth(fill.frame);
            CGFloat ratio = fw / trackW;            // YT's own last-written position
            // YT wrote this fill since we last did: its geometry is the truth,
            // so re-derive the duration from it. Avoid a 0-fill base (song
            // start): the first pulse with width comes within a second.
            if (elapsed > 0.0 && fw > 1.0 && (ratio <= 1.0) &&
                (rebase ? (fabs(fw - lastWritten) > 0.6)
                        : (fabs(fw - lastWritten) > 0.3))) {
                double duration = elapsed / ratio;
                if (duration > 1.0) state[@"dur"] = @(duration);
            }
            double duration = [state[@"dur"] doubleValue];
            // Interpolated width when the clock + duration are known;
            // YT's fill width otherwise. Either way the knob sits on
            // the fill's leading edge, never on stale geometry.
            CGFloat newW = fw;
            if (elapsed > 0.0 && duration > 1.0) {
                newW = (CGFloat)(trackW * (elapsed / duration));
                if (newW < 0.5) newW = 0.5;
                if (newW > trackW) newW = trackW;
                if (fabs(newW - fw) >= 0.25) {
                    [CATransaction begin];
                    [CATransaction setDisableActions:YES];
                    fill.frame = CGRectMake(fx, CGRectGetMinY(fill.frame), newW, th);
                    [CATransaction commit];
                    state[@"written"] = @(newW);
                }
            }
            if (trackW < knobTrackW) continue;      // widest track wins
            // Knob centre = fill leading edge x fill centre line, in
            // scrubber coordinates. The old ky used the WRAP's centre:
            // when the fill sits off-centre in its wrap the dot floated
            // above/below the bar it was meant to ride.
            knobCenter = CGPointMake(CGRectGetMinX(wrap.frame) + fx + newW,
                                     CGRectGetMinY(wrap.frame) + CGRectGetMidY(fill.frame));
            knobTrackMinX = CGRectGetMinX(wrap.frame) + fx;
            knobTrackMaxX = knobTrackMinX + trackW;
            knobTrackW = trackW;
            knobFound = YES;
        }
    }
    if (knobFound) {
        // Clamp to the TRACK's extent, not the scrubber's bounds: the
        // old 6pt-from-the-edge clamp pulled the dot off the fill edge
        // whenever the track was inset, and inset it at both ends.
        CGFloat kx = MIN(MAX(knobCenter.x, knobTrackMinX), knobTrackMaxX);
        YTMUApplyScrubKnob(self, CGPointMake(kx, knobCenter.y));
    } else {
        UIView *knob = objc_getAssociatedObject(self, &kScrubKnobKey);
        if (knob) YTMUSetHidden(knob,YES);
    }
}
%end

@interface YTMPlayerTabView:UIView@end
%hook YTMPlayerTabView
- (void)layoutSubviews{
    %orig;if(!PlayerV2()||CGRectIsEmpty(self.bounds))return;
    if(YTMUMergedLyricsPresent(self))return;
    ApplyGlass(self,CGRectInset(self.bounds,8,4),26,.20);
    for(UIView*v in self.subviews){if(IsButton(v)&&!v.hidden){BOOL selected=(v.accessibilityTraits&UIAccessibilityTraitSelected)!=0;if(selected){ApplyGlass(v,CGRectInset(v.bounds,2,2),MIN(22,CGRectGetHeight(v.bounds)/2),.56);UIVisualEffectView*g=objc_getAssociatedObject(v,kGlass);g.contentView.backgroundColor=YTMUSongAccent(.20);g.layer.borderColor=YTMUSongAccent(.58).CGColor;}else{UIVisualEffectView*g=objc_getAssociatedObject(v,kGlass);g.hidden=YES;v.backgroundColor=UIColor.clearColor;}}}
}
%end

@interface YTMAVSwitch:UIView@end
%hook YTMAVSwitch
- (void)layoutSubviews{%orig;if(!PlayerV2()||CGRectIsEmpty(self.bounds))return;if(YTMUMergedLyricsPresent(self))return;ApplyGlass(self,self.bounds,MIN(22,CGRectGetHeight(self.bounds)/2),.26);}
%end
