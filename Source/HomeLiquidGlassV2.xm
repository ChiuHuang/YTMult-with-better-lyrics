#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import "YTMULiquidGlassPreferences.h"
#import "YTMUVisualStyle.h"

static BOOL YTMUHomeV2Enabled(void){return YTMULGFeatureEnabled(@"homeV2Enabled");}
static char kBrowseTintKey;
static void YTMURoundBrowseImages(UIView*root){Class c=NSClassFromString(@"YTImageView");for(UIView*v in root.subviews){if(c&&[v isKindOfClass:c]){CGFloat w=CGRectGetWidth(v.bounds),h=CGRectGetHeight(v.bounds);if(w>=80&&h>=80){CGFloat r=MIN(18,MIN(w,h)*.09);v.layer.cornerRadius=r;v.layer.cornerCurve=kCACornerCurveContinuous;v.layer.masksToBounds=YES;v.layer.borderWidth=.5;v.layer.borderColor=YTMULGGlassBorder(.28).CGColor;}}YTMURoundBrowseImages(v);}}
@interface YTMBrowseContainerView:UIView@end
%hook YTMBrowseContainerView
-(void)layoutSubviews{%orig;if(!YTMUHomeV2Enabled())return;if(self.backgroundColor!=UIColor.clearColor)self.backgroundColor=UIColor.clearColor;YTMURoundBrowseImages(self);for(UIView*v in self.subviews)if([v isKindOfClass:UIScrollView.class]&&v.backgroundColor!=UIColor.clearColor)v.backgroundColor=UIColor.clearColor;
    // Song wash: a translucent tint from the current song painted behind
    // the first scroll view (index 0), so the home tab follows the song
    // color instead of pure black. Created once; color follows the
    // published artwork tint, clear when no song is playing.
    UIView *wash=objc_getAssociatedObject(self,&kBrowseTintKey);
    if(!wash){
        wash=[[UIView alloc]init];wash.tag=8580;wash.userInteractionEnabled=NO;
        objc_setAssociatedObject(self,&kBrowseTintKey,wash,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self insertSubview:wash atIndex:0];
    }
    if(!CGRectEqualToRect(wash.frame,self.bounds))wash.frame=self.bounds;
    // Backmost every pass: content inserted at index 0 later must not end
    // up under the wash (translucent + touch-transparent, but it would
    // still tint the content above it).
    if(self.subviews.firstObject!=wash)[self sendSubviewToBack:wash];
    UIColor *tint=YTMULGArtworkTint();
    UIColor *washColor=tint?[tint colorWithAlphaComponent:.14]:UIColor.clearColor;
    if(![wash.backgroundColor isEqual:washColor])wash.backgroundColor=washColor;
    if(wash.hidden==!!tint)wash.hidden=!tint;
}
%end
@interface YTMChipCloudScrollableChipView:UIView@end
%hook YTMChipCloudScrollableChipView
-(void)layoutSubviews{%orig;if(!YTMUHomeV2Enabled()||CGRectIsEmpty(self.bounds))return;self.backgroundColor=YTMULGGlassFill();self.layer.cornerRadius=MIN(16,CGRectGetHeight(self.bounds)*.35);self.layer.cornerCurve=kCACornerCurveContinuous;self.layer.borderWidth=.6;self.layer.borderColor=YTMULGGlassBorder(.30).CGColor;self.layer.masksToBounds=YES;}
%end
@interface YTMCarouselShelfHeaderView:UIView@end
%hook YTMCarouselShelfHeaderView
-(void)layoutSubviews{%orig;if(!YTMUHomeV2Enabled())return;self.backgroundColor=UIColor.clearColor;}
%end
@interface YTMLightweightMusicCarouselShelfCell:UICollectionViewCell@end
%hook YTMLightweightMusicCarouselShelfCell
-(void)layoutSubviews{%orig;if(!YTMUHomeV2Enabled())return;self.backgroundColor=UIColor.clearColor;self.contentView.backgroundColor=UIColor.clearColor;self.contentView.layer.cornerCurve=kCACornerCurveContinuous;}
%end
