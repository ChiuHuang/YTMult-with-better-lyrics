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
static char kSpectrumKey;
static char kSpectrumLinkKey;
static char kVolumeKey;
static char kFieldArtKey;
static char kOverlayKey;
static char kOverlayArtKey;
static char kOverlayLinkKey;
static char kNativePlayKey;
static char kNativeShuffleKey;
static char kNativeRepeatKey;
static char kOverlayStateKey;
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
static void ApplyGlass(UIView*h,CGRect f,CGFloat r,CGFloat border){
    UIVisualEffectView*g=Glass(h,UIBlurEffectStyleSystemChromeMaterialDark);
    g.hidden=NO;g.frame=f;g.layer.cornerRadius=r;g.layer.cornerCurve=kCACornerCurveContinuous;
    g.layer.borderWidth=.7;g.layer.borderColor=[UIColor colorWithWhite:1 alpha:border].CGColor;
    // Per-pass work stays frame-only now: YT reuses these views across songs,
    // and the old re-tint made the next track wear the previous track's
    // colour. With a transparent fill there is nothing left to re-tint.
    [h sendSubviewToBack:g];h.backgroundColor=UIColor.clearColor;h.layer.backgroundColor=UIColor.clearColor.CGColor;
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
    v.layer.shadowColor=UIColor.blackColor.CGColor;v.layer.shadowOpacity=opacity;v.layer.shadowRadius=radius;v.layer.shadowOffset=CGSizeMake(0,dy);
}
static BOOL IsButton(UIView*v){return [v isKindOfClass:UIButton.class]||[NSStringFromClass(v.class) containsString:@"Button"];}
static BOOL IsPlay(UIView*v){NSString*s=[NSString stringWithFormat:@"%@ %@",v.accessibilityLabel?:@"",v.accessibilityIdentifier?:@""].lowercaseString;return [s containsString:@"play"]||[s containsString:@"pause"];}
static BOOL IsArtwork(UIView*v){Class c=NSClassFromString(@"YTImageView");return (c&&[v isKindOfClass:c])||([v isKindOfClass:UIImageView.class]&&((UIImageView*)v).image);}
static BOOL KeepBg(NSString*n){return [n hasPrefix:@"YTMGradientScrim"]||[n hasPrefix:@"YTPlayerView"]||[n hasPrefix:@"MLHAMIO"]||[n hasPrefix:@"YTMVideoOverlay"]||[n hasPrefix:@"MPV"]||[n hasPrefix:@"YTVolumeBar"]||[n hasPrefix:@"YTVRCaptionOverlay"];}
// The seek bar must be skipped as a SUBTREE, not as a node. YTMStoryboardScrubber
// does not paint itself: its track is three plain UIViews inside it (dump
// 22-38-55, song 25.49s of 3:27 = 12.3% and the "elapsed" child measured 47pt
// of the 388pt track) -- a node-only exemption still recursed into those
// children and cleared their backgroundColor, so the bar went transparent and
// the full player showed no progress bar at all. Same for a Slider.
static void ClearRoot(UIView*r,NSInteger d){if(!r||d>7)return;for(UIView*v in r.subviews){NSString*n=NSStringFromClass(v.class);if((v.tag>=7318&&v.tag<=7321)||v.tag==8577||KeepBg(n))continue;if([v isKindOfClass:UIVisualEffectView.class])continue;if([n containsString:@"Slider"]||[n containsString:@"Scrubber"])continue;if(!IsArtwork(v)&&![v isKindOfClass:UILabel.class]&&!IsButton(v)){v.backgroundColor=UIColor.clearColor;v.opaque=NO;}ClearRoot(v,d+1);}}
static void Enter(UIView*v){
    if([objc_getAssociatedObject(v,kAnimated)boolValue])return;
    objc_setAssociatedObject(v,kAnimated,@YES,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if(UIAccessibilityIsReduceMotionEnabled())return;
    // Whole-page morph (up-level): the sheet itself springs from a
    // mini-bar-shaped rest pose (scale anchored bottom, .92) while the
    // cover snapshot grows, so cover + title + controls rise together
    // instead of the cover popping over a flat fade.
    // anchorPoint without position compensation shifts the layer by half
    // its height (Build 510: everything offset after the morph). Move
    // position with the anchor so the frame stays put; restore both.
    CGPoint oldAnchor=v.layer.anchorPoint;
    CGPoint oldPos=v.layer.position;
    v.layer.anchorPoint=CGPointMake(.5,1);
    v.layer.position=CGPointMake(oldPos.x+(oldAnchor.x-.5)*CGRectGetWidth(v.bounds),
                                  oldPos.y+(oldAnchor.y-1)*CGRectGetHeight(v.bounds));
    v.alpha=0;v.transform=CGAffineTransformMakeScale(.92,.92);
    [UIView animateWithDuration:.5 delay:0 usingSpringWithDamping:.86 initialSpringVelocity:.24 options:UIViewAnimationOptionAllowUserInteraction animations:^{
        v.alpha=1;v.transform=CGAffineTransformIdentity;
    }completion:^(__unused BOOL f){
        v.layer.anchorPoint=oldAnchor;
        v.layer.position=oldPos;
    }];
    // Continuous mini-to-full morph (Vitrine): snapshot the mini bar's
    // cover (40pt tile, bottom-left of the bar) and grow it into the full
    // player's cover rect while the sheet springs in. The mini bar itself
    // is dismissed by YT during the presentation, so only its frame from
    // the previous layout survives -- the snapshot is taken from the image
    // view still in the hierarchy if YT has not removed it yet, else the
    // cached artwork image at the morph's start frame.
    NSMutableArray *stack=[NSMutableArray arrayWithObject:v];
    UIView *artwork=nil;
    while(stack.count){UIView *u=stack.lastObject;[stack removeLastObject];if(u.tag!=7317&&u.tag!=7331&&u.tag!=7333&&[u isKindOfClass:UIImageView.class]&&((UIImageView*)u).image&&CGRectGetWidth(u.bounds)>=240){artwork=u;break;}[stack addObjectsFromArray:u.subviews];}
    if(artwork){
        UIImage *coverImg=YTMULGCurrentArtwork()?:((UIImageView*)artwork).image;
        CGRect startRect=[artwork convertRect:artwork.bounds toView:nil];
        CGRect miniRect=CGRectZero;
        if(coverImg){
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
                    if([u isKindOfClass:UIImageView.class]&&((UIImageView*)u).image&&!u.hidden&&u.alpha>.5){
                        CGRect r=[u convertRect:u.bounds toView:nil];
                        if(CGRectGetWidth(r)>=30&&CGRectGetWidth(r)<=80){miniRect=r;break;}
                    }
                    [mstack addObjectsFromArray:u.subviews];
                }
            }
        }
        if(coverImg&&!CGRectIsEmpty(miniRect)&&!CGRectIsEmpty(startRect)){
            UIImageView *snap=[[UIImageView alloc]initWithImage:coverImg];
            snap.contentMode=UIViewContentModeScaleAspectFill; snap.clipsToBounds=YES;
            snap.userInteractionEnabled=NO; snap.tag=7317;
            snap.layer.cornerRadius=7; snap.layer.cornerCurve=kCACornerCurveContinuous;
            snap.frame=[v convertRect:miniRect fromView:nil];
            [v addSubview:snap];
            artwork.alpha=0;
            // Failsafe removal: a torn-down morph (quick dismiss) can
            // miss the animation completion, leaving the snapshot
            // parked at the mini rect -- the top-left ghost circle.
            __weak UIImageView *weakSnap=snap;
            __weak UIView *weakArt=artwork;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(1.2*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
                if(weakSnap)[weakSnap removeFromSuperview];
                if(weakArt)weakArt.alpha=1;
            });
            // No crossfade on the snapshot: fading it out over the still-
            // laying-out real cover showed BOTH covers for a few frames
            // (the previous song's frame ghosting through, Build 503
            // screenshot 2). The snapshot lands exactly on the cover rect
            // and is removed in the same beat the real artwork reappears.
            [UIView animateWithDuration:.55 delay:.05 usingSpringWithDamping:.84 initialSpringVelocity:.28
                                options:UIViewAnimationOptionBeginFromCurrentState|UIViewAnimationOptionAllowUserInteraction
                             animations:^{
                snap.frame=[artwork convertRect:artwork.bounds toView:v];
                snap.layer.cornerRadius=MIN(34.,MAX(28.,CGRectGetWidth(artwork.bounds)*.075));
            } completion:^(__unused BOOL f){
                artwork.alpha=1;
                [snap removeFromSuperview];
            }];
        }else{
            artwork.transform=CGAffineTransformMakeScale(.9,.9);artwork.alpha=.5;
            [UIView animateWithDuration:.5 delay:.05 usingSpringWithDamping:.82 initialSpringVelocity:.3 options:UIViewAnimationOptionAllowUserInteraction animations:^{artwork.transform=CGAffineTransformIdentity;artwork.alpha=1;}completion:nil];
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

// ---------------------------------------------------------------------------
// PORTRAIT PLAYER OVERLAY (non-lyrics state): our own Apple Music-style page
// (big cover, title/artist, progress, five-key transport, system volume,
// bottom row) laid over the native player, which stays alive underneath --
// every control forwards to the native action/button instead of replacing
// playback logic. The lyrics-open state is the merged page in LyricsSheet.x;
// both states carry the same bottom stack by design.
// ---------------------------------------------------------------------------
static void YTMUOverlayInvoke(id obj, SEL sel) {
    if (!obj || !sel || ![obj respondsToSelector:sel]) return;
    ((void (*)(id, SEL))objc_msgSend)(obj, sel);
}
static BOOL YTMUOverlayLabelHas(UIView *v, NSString *needle) {
    NSString *s = [NSString stringWithFormat:@"%@ %@ %@",
        v.accessibilityLabel ?: @"", v.accessibilityIdentifier ?: @"",
        [v respondsToSelector:@selector(titleLabel)] && [v isKindOfClass:[UIControl class]]
            ? ((UIControl *)v).accessibilityLabel ?: @"" : @""].lowercaseString;
    return [s containsString:needle.lowercaseString];
}
static NSArray<UIView *> *YTMUOverlayButtonsIn(UIView *root) {
    NSMutableArray *out = [NSMutableArray array];
    if (!root || root.tag == 7330) return out;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *u = stack.lastObject; [stack removeLastObject];
        if (u.tag == 7330) continue;
        if (IsButton(u) && CGRectGetWidth(u.bounds) >= 24 && CGRectGetHeight(u.bounds) >= 24) [out addObject:u];
        [stack addObjectsFromArray:u.subviews];
    }
    return out;
}
static UIView *YTMUOverlayHeaderView(UIView *root) {
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *u = stack.lastObject; [stack removeLastObject];
        if (u.tag == 7330) continue;
        if ([NSStringFromClass(u.class) containsString:@"PlayerHeader"]) return u;
        [stack addObjectsFromArray:u.subviews];
    }
    return nil;
}
// kind: 1 shuffle, 2 repeat/loop, 3 cast, 4 save/add, 6 play, 7 chevron, 8 overflow
static UIView *YTMUOverlayFindButton(UIView *root, int kind) {
    if (kind == 7 || kind == 8) {
        UIView *header = YTMUOverlayHeaderView(root);
        if (!header) return nil;
        NSArray<UIView *> *btns = YTMUOverlayButtonsIn(header);
        if (!btns.count) return nil;
        UIView *best = btns.firstObject;
        for (UIView *b in btns) {
            if (kind == 7 && b.center.x < best.center.x) best = b;
            if (kind == 8 && b.center.x > best.center.x) best = b;
        }
        return best;
    }
    NSArray<UIView *> *btns = YTMUOverlayButtonsIn(root);
    if (kind == 6) {
        UIView *best = nil; CGFloat bestSize = -1;
        for (UIView *b in btns) {
            if (YTMUOverlayLabelHas(b, @"shuffle") || YTMUOverlayLabelHas(b, @"loop") ||
                YTMUOverlayLabelHas(b, @"repeat")) continue;
            CGFloat d = MIN(CGRectGetWidth(b.bounds), CGRectGetHeight(b.bounds));
            if (d > bestSize || (d == bestSize && best && IsPlay(b) && !IsPlay(best))) { bestSize = d; best = b; }
        }
        if (best) return best;
        for (UIView *b in btns) if (IsPlay(b)) return b;
        return nil;
    }
    for (UIView *b in btns) {
        BOOL hit = NO;
        if (kind == 1) hit = YTMUOverlayLabelHas(b, @"shuffle") || YTMUOverlayLabelHas(b, @"隨機") || YTMUOverlayLabelHas(b, @"随机");
        else if (kind == 2) hit = YTMUOverlayLabelHas(b, @"repeat") || YTMUOverlayLabelHas(b, @"loop") || YTMUOverlayLabelHas(b, @"重複") || YTMUOverlayLabelHas(b, @"重复") || YTMUOverlayLabelHas(b, @"循環") || YTMUOverlayLabelHas(b, @"循环");
        else if (kind == 3) hit = YTMUOverlayLabelHas(b, @"cast") || YTMUOverlayLabelHas(b, @"投放");
        else if (kind == 4) hit = YTMUOverlayLabelHas(b, @"save") || YTMUOverlayLabelHas(b, @"儲存") || YTMUOverlayLabelHas(b, @"保存") || YTMUOverlayLabelHas(b, @"library") || YTMUOverlayLabelHas(b, @"加入");
        if (hit) return b;
    }
    return nil;
}
static void YTMUOverlaySendTap(UIView *b);
static void YTMUOverlayPrevNext(id npvc, UIView *root, int kind) {
    SEL sel = kind == 0 ? @selector(didTapPrevButton) : @selector(didTapNextButton);
    if ([npvc respondsToSelector:sel]) { YTMUOverlayInvoke(npvc, sel); return; }
    for (UIView *b in YTMUOverlayButtonsIn(root)) {
        BOOL hit = kind == 0
            ? (YTMUOverlayLabelHas(b, @"previous") || YTMUOverlayLabelHas(b, @"prev") || YTMUOverlayLabelHas(b, @"上一個") || YTMUOverlayLabelHas(b, @"上一个"))
            : (YTMUOverlayLabelHas(b, @"next") || YTMUOverlayLabelHas(b, @"下一個") || YTMUOverlayLabelHas(b, @"下一个"));
        if (hit) { YTMUOverlaySendTap(b); return; }
    }
}
static void YTMUOverlaySendTap(UIView *b) {
    if ([b isKindOfClass:[UIControl class]]) [(UIControl *)b sendActionsForControlEvents:UIControlEventTouchUpInside];
}
static UIButton *YTMUOverlayMakeButton(UIView *parent, id target, SEL act, NSString *sym, CGFloat fontPt, NSInteger tag) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.tag = tag;
    b.tintColor = [UIColor whiteColor];
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithFont:[UIFont systemFontOfSize:fontPt weight:UIFontWeightSemibold]];
        UIImage *img = [[UIImage systemImageNamed:sym withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
        if (img) [b setImage:img forState:UIControlStateNormal];
    }
    if (!b.imageView.image) {
        [b setTitle:sym forState:UIControlStateNormal];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:fontPt];
    }
    b.accessibilityLabel = sym;
    [b addTarget:target action:act forControlEvents:UIControlEventTouchUpInside];
    [parent addSubview:b];
    return b;
}

// YTMNowPlayingViewController's interface arrives via LyricsShared.h's stub
// header import (Headers/YTMNowPlayingViewController.h); do not re-declare it
// here -- a second full interface is a duplicate-definition error.
%hook YTMNowPlayingViewController
- (void)viewDidAppear:(BOOL)a{%orig;if(PlayerV2())Enter(self.view);}
- (void)viewDidDisappear:(BOOL)a{
    %orig;
    // Morph-back: closing the player leaves the mini bar, whose own fade-in
    // runs on the next window entry; here the cover springs .97 -> 1 -> done
    // so the dismissal reads as the cover folding back, not a hard cut.
    if(!PlayerV2()||UIAccessibilityIsReduceMotionEnabled())return;
    // A morph snapshot still parked here would be found as "artwork"
    // below (>=240 wide at full size) and animated instead of removed.
    UIView *staleSnap=[self.view viewWithTag:7317];
    if(staleSnap)[staleSnap removeFromSuperview];
    NSMutableArray *stack=[NSMutableArray arrayWithObject:self.view];
    UIView *artwork=nil;
    while(stack.count){UIView *u=stack.lastObject;[stack removeLastObject];if(u.tag!=7317&&u.tag!=7331&&u.tag!=7333&&[u isKindOfClass:UIImageView.class]&&((UIImageView*)u).image&&CGRectGetWidth(u.bounds)>=240){artwork=u;break;}[stack addObjectsFromArray:u.subviews];}
    if(artwork){
        // Whole-page collapse toward the mini bar dock (bottom-anchored),
        // mirroring Enter: the sheet shrinks down as the cover spring runs.
        UIView *root=self.view;
        CGPoint oldAnchor=root.layer.anchorPoint;
        CGPoint oldPos=root.layer.position;
        root.layer.anchorPoint=CGPointMake(.5,1);
        root.layer.position=CGPointMake(oldPos.x+(oldAnchor.x-.5)*CGRectGetWidth(root.bounds),
                                          oldPos.y+(oldAnchor.y-1)*CGRectGetHeight(root.bounds));
        [UIView animateWithDuration:.45 delay:0 usingSpringWithDamping:.88 initialSpringVelocity:.2 options:UIViewAnimationOptionAllowUserInteraction animations:^{
            root.transform=CGAffineTransformMakeScale(.94,.94);
            root.alpha=.7;
        }completion:^(__unused BOOL f){
            root.transform=CGAffineTransformIdentity;root.alpha=1;
            root.layer.anchorPoint=oldAnchor;
            root.layer.position=oldPos;
        }];
        artwork.transform=CGAffineTransformMakeScale(.97,.97);artwork.alpha=.85;
        [UIView animateWithDuration:.4 delay:0 usingSpringWithDamping:.88 initialSpringVelocity:.2 options:UIViewAnimationOptionAllowUserInteraction animations:^{artwork.transform=CGAffineTransformIdentity;artwork.alpha=1;}completion:nil];
    }
}
- (void)viewDidLayoutSubviews{%orig;if(!PlayerV2()||CGRectGetWidth(self.view.bounds)<300)return;self.view.backgroundColor=UIColor.clearColor;[self.view setOpaque:NO];ClearRoot(self.view,0);
    // Vitrine-style artwork field: the cover itself, softened, fills the
    // player behind every control. One view, created once; the image only
    // swaps when the cached artwork pointer changes.
    UIView *field=objc_getAssociatedObject(self.view,kField);
    UIImage *art=YTMULGCurrentArtwork();
    if(!field){
        field=[[UIView alloc]init]; field.userInteractionEnabled=NO; field.clipsToBounds=YES; field.alpha=.5;
        UIImageView *iv=[[UIImageView alloc]init]; iv.contentMode=UIViewContentModeScaleAspectFill; iv.clipsToBounds=YES; iv.tag=7319; [field addSubview:iv];
        if(!UIAccessibilityIsReduceMotionEnabled()){
            CABasicAnimation *drift=[CABasicAnimation animationWithKeyPath:@"transform.scale"];
            drift.fromValue=@1.0; drift.toValue=@1.08; drift.duration=24;
            drift.autoreverses=YES; drift.repeatCount=HUGE_VALF;
            drift.timingFunction=[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [iv.layer addAnimation:drift forKey:@"ytmuFieldDrift"];
        }
        CAGradientLayer *grad=[CAGradientLayer layer]; grad.colors=@[(id)[UIColor colorWithWhite:0 alpha:.42].CGColor,(id)[UIColor colorWithWhite:0 alpha:.80].CGColor]; grad.locations=@[@0,@1]; grad.name=@"ytmuFieldGradient"; [field.layer addSublayer:grad];
        [self.view insertSubview:field atIndex:0];
        objc_setAssociatedObject(self.view,kField,field,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    field.frame=self.view.bounds; field.hidden=!art;
    UIImageView *fieldImage=(UIImageView*)[field viewWithTag:7319];
    if(fieldImage){fieldImage.frame=field.bounds;UIImage *srcArt=objc_getAssociatedObject(fieldImage,&kFieldArtKey);if(srcArt!=art){objc_setAssociatedObject(fieldImage,&kFieldArtKey,art,OBJC_ASSOCIATION_RETAIN_NONATOMIC);fieldImage.image=art?YTMUBlurredArtwork(art):nil;}}
    for(CALayer *layer in field.layer.sublayers){ if([layer.name isEqualToString:@"ytmuFieldGradient"]) layer.frame=field.bounds; }
    // Level-driven spectrum strip along the field's bottom edge. Heights
    // come from YTMUCurrentAudioLevel (server levels or the live tap peak);
    // with neither source the bars rest flat instead of animating a fake.
    UIView *strip = objc_getAssociatedObject(field, &kSpectrumKey);
    if (!strip) {
        strip = [[UIView alloc] init];
        strip.tag = 8577;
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
        if (!UIAccessibilityIsReduceMotionEnabled()) {
            CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(ytmu_spectrumTick:)];
            [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
            objc_setAssociatedObject(self.view, &kSpectrumLinkKey, link, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    strip.frame = CGRectMake(16, CGRectGetHeight(field.bounds) - 76, CGRectGetWidth(field.bounds) - 32, 56);
    strip.hidden = !art;
    // --- Portrait player overlay (non-lyrics state): build once, frame
    // every pass. Portrait music page only; video mode and landscape keep
    // the native-styled glass layout above untouched.
    {
        CGFloat oW = CGRectGetWidth(self.view.bounds), oH = CGRectGetHeight(self.view.bounds);
        BOOL portraitF = oW <= oH;
        // Positive music-mode evidence instead of "no video surface":
        // the VideoOverlay container exists (sized) in the MUSIC
        // hierarchy too, so the negative check stayed true forever and
        // the overlay never appeared (Builds 517-524 screenshots).
        // The visible artwork carousel cell only exists on the music
        // page; video mode replaces it with the video surface.
        BOOL musicMode = NO;
        if (portraitF) {
            // DFS like every other walk in this file (the BFS level cap
            // missed the cells on device). Any visible Carousel view at
            // cover size, or a big visible artwork image outside our own
            // overlay/field, counts as the music page. The field image
            // (tag 7319) is excluded: it exists in video mode too.
            NSMutableArray *stack = [NSMutableArray arrayWithObject:self.view];
            NSInteger visits = 0;
            while (!musicMode && stack.count && visits++ < 6000) {
                UIView *u = stack.lastObject; [stack removeLastObject];
                if (u.tag == 7330) continue;
                if (!u.hidden && u.alpha > .05) {
                    NSString *cn = NSStringFromClass(u.class);
                    CGFloat bw = CGRectGetWidth(u.bounds), bh = CGRectGetHeight(u.bounds);
                    if (bw >= 200 && bh >= 200 &&
                        ([cn containsString:@"Carousel"] ||
                         (u.tag != 7319 && [u isKindOfClass:UIImageView.class] && ((UIImageView *)u).image))) {
                        musicMode = YES; break;
                    }
                }
                [stack addObjectsFromArray:u.subviews];
            }
        }
        UIView *ov = objc_getAssociatedObject(self.view, &kOverlayKey);
        // Transition-only diagnostics (never per-pass): if the overlay
        // still does not appear on device, one log line says why.
        {
            NSInteger wantState = !portraitF ? 2 : (musicMode ? 1 : 3);
            NSInteger wasState = [objc_getAssociatedObject(self.view, &kOverlayStateKey) integerValue];
            if (wantState != wasState) {
                objc_setAssociatedObject(self.view, &kOverlayStateKey, @(wantState), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                sendDebugLog(wantState == 1 ? @"[MUSIC] player overlay ON" :
                             wantState == 2 ? @"[MUSIC] player overlay OFF (not portrait)" :
                                            @"[MUSIC] player overlay OFF (no music carousel)");
            }
        }
        if (!portraitF || !musicMode) {
            if (ov) ov.hidden = YES;
        } else {
            if (!ov) {
                ov = [[UIView alloc] init];
                ov.tag = 7330;
                ov.backgroundColor = UIColor.clearColor;
                UIImageView *bg = [[UIImageView alloc] init];
                bg.tag = 7331; bg.contentMode = UIViewContentModeScaleAspectFill; bg.clipsToBounds = YES; bg.userInteractionEnabled = NO;
                [ov addSubview:bg];
                CAGradientLayer *grad = [CAGradientLayer layer];
                grad.name = @"ytmuOverlayGradient";
                grad.colors = @[(id)[UIColor colorWithWhite:0 alpha:.42].CGColor, (id)[UIColor colorWithWhite:0 alpha:.80].CGColor];
                grad.locations = @[@0, @1];
                [ov.layer addSublayer:grad];
                UIImageView *cov = [[UIImageView alloc] init];
                cov.tag = 7333; cov.contentMode = UIViewContentModeScaleAspectFill; cov.clipsToBounds = YES; cov.userInteractionEnabled = NO;
                [ov addSubview:cov];
                UILabel *ttl = [[UILabel alloc] init]; ttl.tag = 7334; ttl.font = [UIFont boldSystemFontOfSize:20]; ttl.textColor = UIColor.whiteColor; ttl.lineBreakMode = NSLineBreakByTruncatingTail; [ov addSubview:ttl];
                UILabel *art2 = [[UILabel alloc] init]; art2.tag = 7335; art2.font = [UIFont systemFontOfSize:15]; art2.textColor = [UIColor colorWithWhite:1 alpha:.72]; art2.lineBreakMode = NSLineBreakByTruncatingTail; [ov addSubview:art2];
                UILabel *el = [[UILabel alloc] init]; el.tag = 7336; el.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightRegular]; el.textColor = [UIColor colorWithWhite:1 alpha:.72]; el.text = @"0:00"; [ov addSubview:el];
                UILabel *tot = [[UILabel alloc] init]; tot.tag = 7337; tot.font = el.font; tot.textColor = el.textColor; tot.textAlignment = NSTextAlignmentRight; tot.text = @"0:00"; [ov addSubview:tot];
                UIView *hit = [[UIView alloc] init]; hit.tag = 7338; hit.backgroundColor = UIColor.clearColor;
                UIView *track = [[UIView alloc] init]; track.tag = 7339; track.backgroundColor = [UIColor colorWithWhite:1 alpha:.25]; track.layer.cornerRadius = 1.5; track.layer.masksToBounds = YES; track.userInteractionEnabled = NO;
                UIView *fill = [[UIView alloc] init]; fill.tag = 7340; fill.backgroundColor = [UIColor colorWithWhite:1 alpha:.95]; fill.layer.cornerRadius = 1.5; fill.layer.masksToBounds = YES; fill.userInteractionEnabled = NO;
                [track addSubview:fill];
                UIView *knob = [[UIView alloc] init]; knob.tag = 7341; knob.backgroundColor = UIColor.whiteColor; knob.layer.cornerRadius = 6; knob.layer.masksToBounds = YES;
                knob.layer.shadowColor = UIColor.blackColor.CGColor; knob.layer.shadowOpacity = .25; knob.layer.shadowRadius = 3; knob.layer.shadowOffset = CGSizeMake(0, 1);
                knob.userInteractionEnabled = NO;
                [hit addSubview:track]; [hit addSubview:knob];
                UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(ytmu_overlayScrub:)];
                [hit addGestureRecognizer:pan];
                UITapGestureRecognizer *tapg = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(ytmu_overlayScrub:)];
                [hit addGestureRecognizer:tapg];
                [ov addSubview:hit];
                YTMUOverlayMakeButton(ov, self, @selector(ytmu_overlayChevron:), @"chevron.down", 20, 7348);
                YTMUOverlayMakeButton(ov, self, @selector(ytmu_overlayOverflow:), @"ellipsis", 20, 7349);
                YTMUOverlayMakeButton(ov, self, @selector(ytmu_overlayShuffle:), @"shuffle", 18, 7345);
                YTMUOverlayMakeButton(ov, self, @selector(ytmu_overlayPrev:), @"backward.fill", 22, 7343);
                UIButton *playB = YTMUOverlayMakeButton(ov, self, @selector(ytmu_overlayPlay:), @"pause.fill", 26, 7342);
                playB.backgroundColor = UIColor.whiteColor; playB.tintColor = UIColor.blackColor;
                YTMUOverlayMakeButton(ov, self, @selector(ytmu_overlayNext:), @"forward.fill", 22, 7344);
                YTMUOverlayMakeButton(ov, self, @selector(ytmu_overlayRepeat:), @"repeat", 18, 7346);
                YTMUOverlayMakeButton(ov, self, @selector(ytmu_overlayPlus:), @"plus", 20, 7350);
                YTMUOverlayMakeButton(ov, self, @selector(ytmu_overlayLyrics:), @"quote.bubble", 20, 7351);
                YTMUOverlayMakeButton(ov, self, @selector(ytmu_overlayCast:), @"airplayvideo", 20, 7352);
                YTMUOverlayMakeButton(ov, self, @selector(ytmu_overlayQueue:), @"list.bullet", 20, 7353);
                MPVolumeView *vol = [[MPVolumeView alloc] init];
                vol.tag = 7347; vol.showsVolumeSlider = YES; vol.showsRouteButton = NO;
                for (UIView *sv in vol.subviews) {
                    if ([sv isKindOfClass:[UISlider class]]) {
                        UISlider *sl = (UISlider *)sv;
                        sl.minimumTrackTintColor = [UIColor colorWithWhite:1 alpha:.85];
                        sl.maximumTrackTintColor = [UIColor colorWithWhite:1 alpha:.35];
                        sl.thumbTintColor = UIColor.whiteColor;
                    }
                }
                [ov addSubview:vol];
                objc_setAssociatedObject(self.view, &kOverlayKey, ov, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                [self.view addSubview:ov];
                CADisplayLink *olink = [CADisplayLink displayLinkWithTarget:self selector:@selector(ytmu_overlayTick:)];
                [olink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
                objc_setAssociatedObject(self.view, &kOverlayLinkKey, olink, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            CGFloat safeTop = 0, safeBottom = 0;
            if (@available(iOS 11.0, *)) {
                safeTop = self.view.safeAreaInsets.top; safeBottom = self.view.safeAreaInsets.bottom;
                if (safeTop == 0 && self.view.window) safeTop = self.view.window.safeAreaInsets.top;
                if (safeBottom == 0 && self.view.window) safeBottom = self.view.window.safeAreaInsets.bottom;
            }
            CGFloat margin = 20;
            ov.frame = self.view.bounds;
            ov.hidden = NO;
            UIView *bgv = [ov viewWithTag:7331]; if (bgv) bgv.frame = ov.bounds;
            for (CALayer *layer in ov.layer.sublayers) { if ([layer.name isEqualToString:@"ytmuOverlayGradient"]) layer.frame = ov.bounds; }
            UIView *chev = [ov viewWithTag:7348]; if (chev) chev.frame = CGRectMake(margin, safeTop + 4, 36, 36);
            UIView *ovf = [ov viewWithTag:7349]; if (ovf) ovf.frame = CGRectMake(oW - margin - 36, safeTop + 4, 36, 36);
            CGFloat botRowH = 44;
            CGFloat bottomRowY = oH - safeBottom - botRowH - 6;
            CGFloat volY = bottomRowY - 8 - 30;
            CGFloat transY = volY - 14 - 64;
            CGFloat progHitY = transY - 10 - 26;
            CGFloat timesY = progHitY - 16;
            CGFloat artistY = timesY - 8 - 16;
            CGFloat titleY = artistY - 26;
            CGFloat coverBottom = titleY - 14;
            CGFloat coverSide = MIN(oW - margin * 2, coverBottom - (safeTop + 48));
            if (coverSide < 120) coverSide = 120;
            CGFloat coverY = coverBottom - coverSide;
            UIView *cov = [ov viewWithTag:7333];
            if (cov) {
                cov.frame = CGRectMake(margin, coverY, coverSide, coverSide);
                cov.layer.cornerRadius = MIN(34., MAX(24., coverSide * .07));
                cov.layer.cornerCurve = kCACornerCurveContinuous;
                cov.layer.masksToBounds = YES;
                cov.layer.shadowColor = UIColor.blackColor.CGColor; cov.layer.shadowOpacity = .30; cov.layer.shadowRadius = 18; cov.layer.shadowOffset = CGSizeMake(0, 8);
            }
            UILabel *ttl2 = (UILabel *)[ov viewWithTag:7334];
            UILabel *art3 = (UILabel *)[ov viewWithTag:7335];
            if (ttl2) ttl2.frame = CGRectMake(margin, titleY, MAX(0., oW - margin * 2 - 44), 22);
            if (art3) art3.frame = CGRectMake(margin, artistY, MAX(0., oW - margin * 2 - 44), 16);
            UIView *plusB = [ov viewWithTag:7350]; if (plusB) plusB.frame = CGRectMake(oW - margin - 36, titleY - 2, 36, 36);
            UILabel *el2 = (UILabel *)[ov viewWithTag:7336]; if (el2) el2.frame = CGRectMake(margin, timesY, 60, 12);
            UILabel *tot2 = (UILabel *)[ov viewWithTag:7337]; if (tot2) tot2.frame = CGRectMake(oW - margin - 60, timesY, 60, 12);
            UIView *hit2 = [ov viewWithTag:7338];
            if (hit2) {
                hit2.frame = CGRectMake(margin, progHitY, oW - margin * 2, 26);
                UIView *trk = [hit2 viewWithTag:7339]; if (trk) trk.frame = CGRectMake(0, 11.5, oW - margin * 2, 3);
            }
            UIView *shuf = [ov viewWithTag:7345], *prevB = [ov viewWithTag:7343], *playB2 = [ov viewWithTag:7342], *nextB = [ov viewWithTag:7344], *repB = [ov viewWithTag:7346];
            CGFloat sumW = 40 + 48 + 64 + 48 + 40;
            CGFloat tsp = MIN(30., MAX(10., (oW - sumW) / 4.0));
            CGFloat tx = (oW - (sumW + tsp * 4)) / 2.0;
            if (shuf) { shuf.frame = CGRectMake(tx, transY + 12, 40, 40); tx += 40 + tsp; }
            if (prevB) { prevB.frame = CGRectMake(tx, transY + 8, 48, 48); tx += 48 + tsp; }
            if (playB2) { playB2.frame = CGRectMake(tx, transY, 64, 64); playB2.layer.cornerRadius = 32; playB2.layer.cornerCurve = kCACornerCurveContinuous; playB2.layer.masksToBounds = YES; tx += 64 + tsp; }
            if (nextB) { nextB.frame = CGRectMake(tx, transY + 8, 48, 48); tx += 48 + tsp; }
            if (repB) { repB.frame = CGRectMake(tx, transY + 12, 40, 40); }
            UIView *volv = [ov viewWithTag:7347]; if (volv) volv.frame = CGRectMake(margin, volY, oW - margin * 2, 30);
            UIView *lyrB = [ov viewWithTag:7351]; if (lyrB) lyrB.frame = CGRectMake(margin, bottomRowY, 44, 44);
            UIView *castB = [ov viewWithTag:7352]; if (castB) castB.frame = CGRectMake(oW / 2.0 - 22, bottomRowY, 44, 44);
            UIView *queueB = [ov viewWithTag:7353]; if (queueB) queueB.frame = CGRectMake(oW - margin - 44, bottomRowY, 44, 44);
            if (castB) castB.hidden = !YTMUOverlayFindButton(self.view, 3);
            if (plusB) plusB.hidden = !YTMUOverlayFindButton(self.view, 4);
            UIImage *oArt = YTMULGCurrentArtwork();
            if (!oArt) {
                NSMutableArray *astack = [NSMutableArray arrayWithObject:self.view];
                while (astack.count && !oArt) {
                    UIView *u = astack.lastObject; [astack removeLastObject];
                    if (u.tag == 7330) continue;
                    if ([u isKindOfClass:UIImageView.class] && ((UIImageView *)u).image && CGRectGetWidth(u.bounds) >= 240) oArt = ((UIImageView *)u).image;
                    [astack addObjectsFromArray:u.subviews];
                }
            }
            if (oArt && cov) {
                UIImage *stored = objc_getAssociatedObject(cov, &kOverlayArtKey);
                if (stored != oArt) {
                    objc_setAssociatedObject(cov, &kOverlayArtKey, oArt, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    ((UIImageView *)cov).image = oArt;
                    if (bgv && [bgv isKindOfClass:UIImageView.class]) ((UIImageView *)bgv).image = YTMUBlurredArtwork(oArt);
                }
            }
            NSString *oTitle = YTMUCurrentNowPlayingTitle();
            NSString *oArtist = YTMUCurrentNowPlayingArtist();
            if (!oTitle.length || !oArtist.length) {
                @try {
                    YTPlayerViewController *pl = g_activePlayer;
                    if (pl && [pl respondsToSelector:@selector(playerResponse)]) {
                        YTPlayerResponse *resp = pl.playerResponse;
                        if (resp && [resp respondsToSelector:@selector(playerData)]) {
                            YTIPlayerResponse *data = resp.playerData;
                            if (data && [data respondsToSelector:@selector(videoDetails)]) {
                                YTIVideoDetails *det = data.videoDetails;
                                if (det) {
                                    if (!oTitle.length && [det respondsToSelector:@selector(title)]) {
                                        NSString *raw = det.title;
                                        if (raw.length) oTitle = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                                    }
                                    if (!oArtist.length && [det respondsToSelector:@selector(author)]) {
                                        NSString *raw = det.author;
                                        if (raw.length) oArtist = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                                    }
                                }
                            }
                        }
                    }
                } @catch (NSException *e) { }
            }
            if (oTitle.length && [oTitle isEqualToString:oArtist]) oArtist = nil;
            if (ttl2 && oTitle.length && ![ttl2.text isEqualToString:oTitle]) ttl2.text = oTitle;
            if (art3 && oArtist.length && ![art3.text isEqualToString:oArtist]) art3.text = oArtist;
            [self.view bringSubviewToFront:ov];
        }
    }
}
%new
- (void)ytmu_spectrumTick:(CADisplayLink *)link {
    (void)link;
    UIView *field = objc_getAssociatedObject(self.view, kField);
    if (!field || field.hidden) return;
    UIView *strip = objc_getAssociatedObject(field, &kSpectrumKey);
    if (!strip || strip.hidden) return;
    float level = YTMUCurrentAudioLevel();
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
- (void)ytmu_overlayTick:(CADisplayLink *)link {
    (void)link;
    UIView *ov = objc_getAssociatedObject(self.view, &kOverlayKey);
    if (!ov || ov.hidden || !ov.window) return;
    double cur = 0, total = 0;
    if (g_activePlayer && [g_activePlayer respondsToSelector:@selector(currentVideoMediaTime)]) cur = [g_activePlayer currentVideoMediaTime];
    if (g_activePlayer && [g_activePlayer respondsToSelector:@selector(currentVideoTotalMediaTime)]) total = [g_activePlayer currentVideoTotalMediaTime];
    UIView *hit = [ov viewWithTag:7338];
    UIView *fill = hit ? [hit viewWithTag:7340] : nil;
    UIView *knob = hit ? [hit viewWithTag:7341] : nil;
    UILabel *el = (UILabel *)[ov viewWithTag:7336];
    UILabel *tot = (UILabel *)[ov viewWithTag:7337];
    if (hit && fill) {
        BOOL scrubbing = NO;
        for (UIGestureRecognizer *gr in hit.gestureRecognizers) {
            if ([gr isKindOfClass:[UIPanGestureRecognizer class]] &&
                (gr.state == UIGestureRecognizerStateBegan || gr.state == UIGestureRecognizerStateChanged)) scrubbing = YES;
        }
        CGFloat trackW = CGRectGetWidth(hit.bounds);
        CGFloat ratio = total > 0 ? MIN(1., MAX(0., (CGFloat)(cur / total))) : 0;
        if (!scrubbing) {
            CGFloat fw = floor(trackW * ratio);
            if (fabs(CGRectGetWidth(fill.frame) - fw) >= .25) {
                [CATransaction begin]; [CATransaction setDisableActions:YES];
                fill.frame = CGRectMake(0, 0, fw, 3);
                [CATransaction commit];
            }
            if (knob) knob.center = CGPointMake(MIN(trackW, MAX(0., trackW * ratio)), CGRectGetHeight(hit.bounds) / 2.0);
        }
    }
    if (el) {
        int secs = (int)lround(MAX(0., cur));
        NSString *s = [NSString stringWithFormat:@"%d:%02d", secs / 60, secs % 60];
        if (![el.text isEqualToString:s]) el.text = s;
    }
    if (tot) {
        int secs = (int)lround(MAX(0., total));
        NSString *s = [NSString stringWithFormat:@"%d:%02d", secs / 60, secs % 60];
        if (![tot.text isEqualToString:s]) tot.text = s;
    }
    UIView *np = objc_getAssociatedObject(ov, &kNativePlayKey);
    if (!np || !np.superview) {
        np = YTMUOverlayFindButton(self.view, 6);
        if (np) objc_setAssociatedObject(ov, &kNativePlayKey, np, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    UIButton *playB = (UIButton *)[ov viewWithTag:7342];
    if (np && playB) {
        if (@available(iOS 13.0, *)) {
            BOOL playing = YTMUOverlayLabelHas(np, @"pause") || YTMUOverlayLabelHas(np, @"暫停") || YTMUOverlayLabelHas(np, @"暂停");
            NSString *sym = playing ? @"pause.fill" : @"play.fill";
            NSString *storedSym = objc_getAssociatedObject(playB, &kGlyphKey);
            if (![storedSym isEqualToString:sym]) {
                objc_setAssociatedObject(playB, &kGlyphKey, sym, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithFont:[UIFont systemFontOfSize:26 weight:UIFontWeightSemibold]];
                UIImage *img = [[UIImage systemImageNamed:sym withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
                if (img) [playB setImage:img forState:UIControlStateNormal];
            }
        }
    }
    struct { int kind; NSInteger tag; const void *key; } modes[2] = {
        {1, 7345, &kNativeShuffleKey}, {2, 7346, &kNativeRepeatKey}
    };
    for (int i = 0; i < 2; i++) {
        UIButton *b = (UIButton *)[ov viewWithTag:modes[i].tag];
        if (!b) continue;
        UIView *nb = objc_getAssociatedObject(ov, modes[i].key);
        if (!nb || !nb.superview) {
            nb = YTMUOverlayFindButton(self.view, modes[i].kind);
            if (nb) objc_setAssociatedObject(ov, modes[i].key, nb, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        BOOL on = nb && (nb.accessibilityTraits & UIAccessibilityTraitSelected) != 0;
        b.tintColor = on ? UIColor.whiteColor : [UIColor colorWithWhite:1 alpha:.55];
    }
}
%new
- (void)ytmu_overlayScrub:(UIGestureRecognizer *)gr {
    UIView *hit = gr.view;
    if (!hit) return;
    CGFloat w = CGRectGetWidth(hit.bounds);
    if (w <= 0) return;
    CGPoint p = [gr locationInView:hit];
    CGFloat ratio = MIN(1., MAX(0., p.x / w));
    UIView *fill = [hit viewWithTag:7340];
    UIView *knob = [hit viewWithTag:7341];
    if (fill) fill.frame = CGRectMake(0, 0, floor(w * ratio), 3);
    if (knob) knob.center = CGPointMake(w * ratio, CGRectGetHeight(hit.bounds) / 2.0);
    if (gr.state == UIGestureRecognizerStateEnded) {
        double total = 0;
        if (g_activePlayer && [g_activePlayer respondsToSelector:@selector(currentVideoTotalMediaTime)]) total = [g_activePlayer currentVideoTotalMediaTime];
        if (total > 0 && g_activePlayer && [g_activePlayer respondsToSelector:@selector(seekToTime:)]) {
            ((void (*)(id, SEL, CGFloat))objc_msgSend)(g_activePlayer, @selector(seekToTime:), (CGFloat)(ratio * total));
        }
    }
}
%new
- (void)ytmu_overlayPlay:(UIButton *)sender {
    (void)sender;
    if ([self respondsToSelector:@selector(didTapPlayPauseButton)]) {
        YTMUOverlayInvoke(self, @selector(didTapPlayPauseButton));
        return;
    }
    if (g_activePlayer && [g_activePlayer respondsToSelector:@selector(togglePlayPause)]) {
        YTMUOverlayInvoke(g_activePlayer, @selector(togglePlayPause));
        return;
    }
    UIView *np = YTMUOverlayFindButton(self.view, 6);
    BOOL playing = np && (YTMUOverlayLabelHas(np, @"pause") || YTMUOverlayLabelHas(np, @"暫停"));
    if (g_activePlayer) YTMUOverlayInvoke(g_activePlayer, playing ? @selector(pause) : @selector(play));
}
%new - (void)ytmu_overlayPrev:(UIButton *)s { (void)s; YTMUOverlayPrevNext(self, self.view, 0); }
%new - (void)ytmu_overlayNext:(UIButton *)s { (void)s; YTMUOverlayPrevNext(self, self.view, 1); }
%new - (void)ytmu_overlayShuffle:(UIButton *)s { (void)s; YTMUOverlaySendTap(YTMUOverlayFindButton(self.view, 1)); }
%new - (void)ytmu_overlayRepeat:(UIButton *)s { (void)s; YTMUOverlaySendTap(YTMUOverlayFindButton(self.view, 2)); }
%new - (void)ytmu_overlayChevron:(UIButton *)s { (void)s; YTMUOverlaySendTap(YTMUOverlayFindButton(self.view, 7)); }
%new - (void)ytmu_overlayOverflow:(UIButton *)s { (void)s; YTMUOverlaySendTap(YTMUOverlayFindButton(self.view, 8)); }
%new - (void)ytmu_overlayPlus:(UIButton *)s { (void)s; YTMUOverlaySendTap(YTMUOverlayFindButton(self.view, 4)); }
%new - (void)ytmu_overlayCast:(UIButton *)s { (void)s; YTMUOverlaySendTap(YTMUOverlayFindButton(self.view, 3)); }
%new - (void)ytmu_overlayLyrics:(UIButton *)s { (void)s; openLyricsFromViewController(self); }
%new
- (void)ytmu_overlayQueue:(UIButton *)s {
    (void)s;
    for (NSString *name in @[@"didTapQueueButton", @"showQueue", @"openQueue", @"presentQueue"]) {
        SEL sel = NSSelectorFromString(name);
        if ([self respondsToSelector:sel]) { YTMUOverlayInvoke(self, sel); return; }
    }
}
%end

@interface YTMPlayerHeaderView:UIView@end
%hook YTMPlayerHeaderView
- (void)layoutSubviews{
    %orig;if(!PlayerV2()||CGRectGetWidth(self.bounds)<300)return;
    self.backgroundColor=UIColor.clearColor;self.opaque=NO;
    NSMutableArray*buttons=[NSMutableArray array];for(UIView*v in self.subviews)if(IsButton(v)&&!v.hidden&&CGRectGetWidth(v.bounds)>=30)[buttons addObject:v];
    for(UIView*v in buttons){ApplyCircle(v,.26);ApplyDrop(v,.20,8,3);}
    // Audio / Video stays one grouped glass switch when present: it is a
    // two-up control, so a pill is the right shape there, not a circle.
    for(UIView*v in self.subviews){NSString*n=NSStringFromClass(v.class);if([n containsString:@"Switch"]||[n containsString:@"Segment"]){ApplyGlass(v,v.bounds,MIN(23,CGRectGetHeight(v.bounds)/2),.26);}}
}
%end

@interface YTMPlayerCarouselCell:UICollectionViewCell@end
%hook YTMPlayerCarouselCell
- (void)prepareForReuse{%orig;self.contentView.alpha=1;self.contentView.transform=CGAffineTransformIdentity;[self setNeedsLayout];}
- (void)didMoveToWindow{%orig;[self setNeedsLayout];if(self.window)[self layoutIfNeeded];}
- (void)layoutSubviews{
    %orig;if(!PlayerV2()||CGRectGetWidth(self.bounds)<300)return;
    self.backgroundColor=UIColor.clearColor;self.contentView.backgroundColor=UIColor.clearColor;self.contentView.opaque=NO;self.clipsToBounds=NO;
    NSMutableArray*queue=[NSMutableArray arrayWithObject:self.contentView];
    while(queue.count){UIView*v=queue.firstObject;[queue removeObjectAtIndex:0];[queue addObjectsFromArray:v.subviews];if(IsArtwork(v)&&CGRectGetWidth(v.bounds)>=240&&CGRectGetHeight(v.bounds)>=240){v.layer.cornerRadius=MIN(34.,MAX(28.,CGRectGetWidth(v.bounds)*.075));v.layer.cornerCurve=kCACornerCurveContinuous;v.layer.masksToBounds=YES;v.layer.borderWidth=.8;v.layer.borderColor=[UIColor colorWithWhite:1 alpha:.22].CGColor;ApplyDrop(v.superview,.30,24,12);
        // LANDSCAPE CROP: in landscape the artwork mount is 16:9 while the
        // album cover is 1:1, and YT letterboxes it -- black (or the ambient
        // ambient-tint fill) bars stick out around the square art. AspectFill
        // crops instead of fitting; when the aspects already match (every
        // portrait square mount) fill and fit are identical, so this is a
        // landscape-only difference and needs no orientation check.</think><tool_call>edit<arg_key>newString</arg_key><arg_value>    while(queue.count){UIView*v=queue.firstObject;[queue removeObjectAtIndex:0];[queue addObjectsFromArray:v.subviews];if(IsArtwork(v)&&CGRectGetWidth(v.bounds)>=240&&CGRectGetHeight(v.bounds)>=240){v.layer.cornerRadius=MIN(34.,MAX(28.,CGRectGetWidth(v.bounds)*.075));v.layer.cornerCurve=kCACornerCurveContinuous;v.layer.masksToBounds=YES;v.layer.borderWidth=.8;v.layer.borderColor=[UIColor colorWithWhite:1 alpha:.22].CGColor;ApplyDrop(v.superview,.30,24,12);
        // LANDSCAPE CROP: in landscape the artwork mount is 16:9 while the
        // album cover is 1:1, and YT letterboxes the fit -- black (or YT's
        // ambient tint) bars stick out around the square art. AspectFill
        // crops instead of fitting; when the aspects already match (a
        // portrait square mount, or a real 16:9 MV still) fill and fit
        // render identically, so no orientation check is needed.
        ((UIImageView*)v).contentMode=UIViewContentModeScaleAspectFill;
        // The black base behind the card must wear the SAME radius, or its
        // own corners peek out past the artwork's clip and the card reads
        // as "image radius != base radius". cornerRadius rounds a layer's
        // background paint WITHOUT masksToBounds, so this must not set
        // clipping here -- the drop shadow lives on these views and a clip
        // would amputate it.
        for(UIView*base=v.superview;base&&base!=self.contentView&&base!=self;base=base.superview){base.layer.cornerRadius=MIN(34.,MAX(28.,CGRectGetWidth(v.bounds)*.075));base.layer.cornerCurve=kCACornerCurveContinuous;}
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
            if (ar > .8 && ar < 1.25) {
                // Shrink harder than the old .06: at .06 the neighbour's
                // edge still peeked into the centered page during the
                // swipe (Build 503 screenshot 3's bright frame on the
                // left/top). .12 + stronger dim keeps only a hint of it.
                v.transform = CGAffineTransformMakeScale(1 - .12 * dist, 1 - .12 * dist);
                v.alpha = 1 - .45 * dist;
            }
        }}}
}
%end

@interface YTMNowPlayingView:UIView@end
%hook YTMNowPlayingView
- (void)layoutSubviews{
    %orig;if(!PlayerV2())return;self.backgroundColor=UIColor.clearColor;self.opaque=NO;
    for(UIView*v in self.subviews){
        NSString *clsName=NSStringFromClass(v.class);
        if([clsName containsString:@"YTQTMButton"]||[clsName hasPrefix:@"YTQQ"])continue;
        if([v isKindOfClass:UILabel.class]){UILabel*l=(UILabel*)v;if(l.font.pointSize>=18&&!l.adjustsFontSizeToFitWidth){l.font=[UIFont fontWithDescriptor:[l.font.fontDescriptor fontDescriptorWithSymbolicTraits:l.font.fontDescriptor.symbolicTraits|UIFontDescriptorTraitBold] size:l.font.pointSize];l.adjustsFontSizeToFitWidth=YES;l.minimumScaleFactor=.75;l.lineBreakMode=NSLineBreakByTruncatingTail;}l.layer.shadowColor=UIColor.blackColor.CGColor;l.layer.shadowOpacity=.28;l.layer.shadowRadius=4;l.layer.shadowOffset=CGSizeMake(0,1);}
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
                g.hidden=NO;g.frame=v.bounds;g.layer.cornerRadius=h/2;g.layer.cornerCurve=kCACornerCurveContinuous;
                g.contentView.backgroundColor=UIColor.clearColor;
                g.layer.borderColor=[UIColor colorWithWhite:1 alpha:.24].CGColor;g.layer.borderWidth=.6;
                // the glass sits AT index 0 (behind YT's own pill paint);
                // behind an OPAQUE stock background it is invisible, so
                // clear the host's own fill and let the glass carry it.
                v.backgroundColor=UIColor.clearColor;v.layer.backgroundColor=UIColor.clearColor.CGColor;
                [v sendSubviewToBack:g];
            }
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
                controls.frame = f;
                y = CGRectGetMinY(cf) + 4;
                place = YES;
            }
            pill.hidden = !place;
            if (place) {
                pill.frame = CGRectMake(CGRectGetMinX(tf), y, CGRectGetWidth(tf), 30);
                UIView *glass = [pill viewWithTag:8578];
                UIView *vol = [pill viewWithTag:8579];
                if (glass) glass.frame = pill.bounds;
                if (vol) vol.frame = CGRectInset(pill.bounds, 10, 2);
                [self bringSubviewToFront:pill];
            }
        } else if (pill) {
            pill.hidden = YES;
        }
    }
}
%end

@interface YTMPlayerControlsView:UIView@end
%hook YTMPlayerControlsView
- (void)layoutSubviews{
    %orig;if(!PlayerV2()||CGRectGetWidth(self.bounds)<300)return;self.backgroundColor=UIColor.clearColor;
    // Play/pause is separated from the rest by a brighter edge and a deeper
    // drop, not by size: the old 1.08x transform was rewritten on every layout
    // pass (YT animates this button itself, so it fought the tap animation) and
    // YT already draws it larger than its siblings.
    // The RED on next/prev/pause was never this hook's glass (only Play got
    // the accent): it is YT's own icon tint -- the button tintColor inherits
    // into the template glyphs and YT's accent is red. Set the glyph ink in
    // the same pass: the song's vivid accent when there is a sampled colour,
    // plain white when there is not. tintColor reaches template subimages
    // through the normal inheritance, so one write per button covers the
    // glyph whatever view actually draws it.
    CGFloat hInk = 0, sInk = 0, bInk = 0;
    UIColor *ink = YTMUSongHue(YTMULGArtworkTint(), &hInk, &sInk, &bInk)
        ? YTMUSongAccent(1.0) : UIColor.whiteColor;
    NSMutableArray<UIView *> *btns = [NSMutableArray array];
    for (UIView *v in self.subviews) { if (!IsButton(v) || v.hidden || CGRectGetWidth(v.bounds) < 34) continue; [btns addObject:v]; }
    [btns sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) { return a.center.x < b.center.x ? NSOrderedAscending : a.center.x > b.center.x ? NSOrderedDescending : NSOrderedSame; }];
    // Play/pause is the largest button (72pt centre vs 56pt siblings in the
    // sheet controls, 56 vs 40 in the video overlay). The old first-IsPlay
    // pick sorted by x, so a shuffle label containing "play" won playBtn and
    // the real centre button kept its stock glyph.
    UIView *playBtn = nil;
    CGFloat playSize = -1;
    for (UIView *v in btns) {
        NSString *cn = NSStringFromClass(v.class);
        if ([cn containsString:@"Shuffle"] || [cn containsString:@"Loop"]) continue;
        CGFloat d = MIN(CGRectGetWidth(v.bounds), CGRectGetHeight(v.bounds));
        if (d > playSize || (d == playSize && playBtn && IsPlay(v) && !IsPlay(playBtn))) { playSize = d; playBtn = v; }
    }
    if (!playBtn) for (UIView *v in btns) if (IsPlay(v)) { playBtn = v; break; }
    for (UIView *v in btns) {
        BOOL play = playBtn ? (v == playBtn) : IsPlay(v);
        CGFloat d = MIN(CGRectGetWidth(v.bounds), CGRectGetHeight(v.bounds));
        ApplyGlass(v, v.bounds, d / 2, play ? .58 : .26);
        UIVisualEffectView *g = objc_getAssociatedObject(v, kGlass);
        g.contentView.backgroundColor = play ? YTMUSongAccent(.26) : UIColor.clearColor;
        if (play) g.layer.borderColor = YTMUSongAccent(.56).CGColor;
        v.tintColor = ink;
        ApplyDrop(v, play ? .30 : .10, play ? 15 : 5, play ? 6 : 2);
        // Vitrine-style glyphs: one consistent SF Symbol set drawn over YT's
        // own buttons (actions untouched). Play/pause follows YT's label;
        // prev/next are play's immediate neighbours, so shuffle/repeat
        // keep their stock glyphs in the five-button rows too.
        NSString *sym = nil;
        if (play) {
            NSString *label = [NSString stringWithFormat:@"%@ %@", ([v respondsToSelector:@selector(accessibilityLabel)] ? v.accessibilityLabel : nil) ?: @"", ([v respondsToSelector:@selector(accessibilityIdentifier)] ? v.accessibilityIdentifier : nil) ?: @""].lowercaseString;
            sym = ([label containsString:@"pause"] || [label containsString:@"暫停"] || [label containsString:@"暂停"]) ? @"pause.fill" : @"play.fill";
        } else if (playBtn) {
            NSUInteger pi = [btns indexOfObject:playBtn], vi = [btns indexOfObject:v];
            if (vi + 1 == pi) sym = @"backward.fill";
            else if (vi == pi + 1) sym = @"forward.fill";
        }
        if (sym.length && [v respondsToSelector:@selector(setImage:forState:)] && [v respondsToSelector:@selector(currentImage)]) {
            UIImage *stored = objc_getAssociatedObject(v, &kGlyphKey);
            if (((UIButton *)v).currentImage != stored) {
                UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithFont:[UIFont systemFontOfSize:d * 0.40 weight:UIFontWeightSemibold]];
                UIImage *img = [[UIImage systemImageNamed:sym withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
                if (img) {
                    [(UIButton *)v setImage:img forState:UIControlStateNormal];
                    objc_setAssociatedObject(v, &kGlyphKey, img, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
        }
    }
}
%end

@interface YTMTimeControl:UIView@end
%hook YTMTimeControl
- (void)layoutSubviews{%orig;if(!PlayerV2())return;self.backgroundColor=UIColor.clearColor;self.layer.cornerCurve=kCACornerCurveContinuous;for(UIView*v in self.subviews){NSString*n=NSStringFromClass(v.class);if([n containsString:@"Slider"]||[n containsString:@"Scrubber"]){v.layer.cornerRadius=MIN(3,CGRectGetHeight(v.bounds)/2);v.layer.cornerCurve=kCACornerCurveContinuous;}}}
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
// visible chrome sized against the 2-4pt bar (12pt), not against YT's plate.
static char kScrubKnobKey;
static void YTMUApplyScrubKnob(UIView *scrub, CGPoint center) {
    UIView *knob = objc_getAssociatedObject(scrub, &kScrubKnobKey);
    if (!knob) {
        knob = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12.0, 12.0)];
        knob.layer.cornerRadius = 6.0;
        knob.layer.cornerCurve = kCACornerCurveContinuous;
        knob.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.92];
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
    if (knob.hidden) { knob.hidden = NO; [scrub bringSubviewToFront:knob]; }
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
    if (!g_activePlayer) return;
    double elapsed = 0.0;
    if ([g_activePlayer respondsToSelector:@selector(currentVideoMediaTime)]) {
        elapsed = [g_activePlayer currentVideoMediaTime];
    } else if ([g_activePlayer respondsToSelector:@selector(currentMediaTime)]) {
        elapsed = [g_activePlayer currentMediaTime];
    }
    if (elapsed <= 0.0) return;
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
    CGPoint knobCenter = CGRectZero.origin;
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
            if (fw > 1.0 && (ratio <= 1.0) &&
                (rebase ? (fabs(fw - lastWritten) > 0.6)
                        : (fabs(fw - lastWritten) > 0.3))) {
                double duration = elapsed / ratio;
                if (duration > 1.0) state[@"dur"] = @(duration);
            }
            double duration = [state[@"dur"] doubleValue];
            if (duration <= 1.0) continue;          // no reliable base yet
            CGFloat newW = (CGFloat)(trackW * (elapsed / duration));
            if (newW < 0.5) newW = 0.5;
            if (newW > trackW) newW = trackW;
            if (fabs(newW - fw) >= 0.25) {
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                fill.frame = CGRectMake(fx, CGRectGetMinY(fill.frame), newW, th);
                [CATransaction commit];
                state[@"written"] = @(newW);
            }
            // Knob rides the fill's leading edge in SCRUBBER coordinates: the
            // fill frame is in wrap space, so offset by the wrap's origin.
            CGFloat kx = CGRectGetMinX(wrap.frame) + newW;
            CGFloat ky = CGRectGetMinY(wrap.frame) + CGRectGetHeight(wrap.frame) / 2.0;
            knobCenter = CGPointMake(kx, ky);
            knobFound = YES;
        }
    }
    if (knobFound) {
        CGFloat kx = MIN(MAX(knobCenter.x, 6.0), CGRectGetWidth(self.bounds) - 6.0);
        YTMUApplyScrubKnob(self, CGPointMake(kx, knobCenter.y));
    }
}
%end

@interface YTMPlayerTabView:UIView@end
%hook YTMPlayerTabView
- (void)layoutSubviews{
    %orig;if(!PlayerV2()||CGRectIsEmpty(self.bounds))return;ApplyGlass(self,CGRectInset(self.bounds,8,4),26,.20);
    for(UIView*v in self.subviews){if(IsButton(v)&&!v.hidden){BOOL selected=(v.accessibilityTraits&UIAccessibilityTraitSelected)!=0;if(selected){ApplyGlass(v,CGRectInset(v.bounds,2,2),MIN(22,CGRectGetHeight(v.bounds)/2),.56);UIVisualEffectView*g=objc_getAssociatedObject(v,kGlass);g.contentView.backgroundColor=YTMUSongAccent(.20);g.layer.borderColor=YTMUSongAccent(.58).CGColor;}else{UIVisualEffectView*g=objc_getAssociatedObject(v,kGlass);g.hidden=YES;v.backgroundColor=UIColor.clearColor;}}}
}
%end

@interface YTMAVSwitch:UIView@end
%hook YTMAVSwitch
- (void)layoutSubviews{%orig;if(!PlayerV2()||CGRectIsEmpty(self.bounds))return;ApplyGlass(self,self.bounds,MIN(22,CGRectGetHeight(self.bounds)/2),.26);}
%end
