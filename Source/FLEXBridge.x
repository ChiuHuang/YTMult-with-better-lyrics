#import <UIKit/UIKit.h>
#import <objc/message.h>
#import "LyricsShared.h"

// FLEX bridge (AutoFLEX pattern, gated): vendored FLEX lives in
// Source/FLEX and is always compiled in, but its explorer only opens
// from here or the Debug page -- and only while a debug device token
// is enrolled, so regular listeners never see it. Runtime lookup keeps
// this file independent of FLEX headers.
static void YTMUFLEXShowExplorer(void) {
    @try {
        Class mgrCls = NSClassFromString(@"FLEXManager");
        if (!mgrCls) return;
        SEL sharedSel = NSSelectorFromString(@"sharedManager");
        if (![mgrCls respondsToSelector:sharedSel]) return;
        id mgr = ((id (*)(id, SEL))objc_msgSend)(mgrCls, sharedSel);
        SEL showSel = NSSelectorFromString(@"showExplorer");
        if (mgr && [mgr respondsToSelector:showSel]) {
            ((void (*)(id, SEL))objc_msgSend)(mgr, showSel);
        }
    } @catch (NSException *e) { }
}

@interface UIStatusBarWindow : UIWindow
@end

%hook UIStatusBarWindow
- (id)initWithFrame:(CGRect)frame {
    self = %orig;
    if (self) {
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(ytmu_flexLongPress:)];
        lp.minimumPressDuration = 0.6;
        [self addGestureRecognizer:lp];
    }
    return self;
}

%new
- (void)ytmu_flexLongPress:(UILongPressGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateBegan) return;
    if (!(YTMUDebugDeviceEnabled() && YTMUDebugDeviceToken().length)) return;
    YTMUFLEXShowExplorer();
}
%end

// Shared entry for the Debug page row (DebugSettingsController.m calls
// through this so the FLEXManager symbols stay behind one runtime hop).
void YTMUDebugShowFLEX(void) {
    YTMUFLEXShowExplorer();
}
