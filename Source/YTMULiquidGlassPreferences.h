#ifndef YTMULiquidGlassPreferences_h
#define YTMULiquidGlassPreferences_h

#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>

// YTMUAppSettingBool is DEFINED in LyricsCore.x, which Theos compiles as
// Objective-C (C linkage). Every Liquid Glass .xm is Objective-C++ and pulls
// this header in, so the declaration has to carry C linkage explicitly or
// the call mangles to _Z18YTMUAppSettingBoolP10NSString8ObjCBool and the V2
// stack fails to link. LiquidGlass.xm imports BOTH this header and
// LyricsShared.h (where the same function is declared inside its own
// extern "C" block) -- two declarations of one name with different language
// linkage in a single scope is ill-formed, so both must agree.
@class UIImage;
@class UIColor;

#ifdef __cplusplus
extern "C" {
#endif

UIImage *YTMULGCurrentArtwork(void);
UIColor *YTMULGCurrentArtworkMean(void);

// The sampled artwork MEAN, passed through with NO sage/olive blend. The old
// artwork-derived surfaces (player gradient, backdrop tint/wash, glass fills)
// blended every colour 22-36% toward the fixed sage/olive palette -- a yellow
// cast that a blue cover cannot survive ("why does a blue cover have yellow
// glass"). A surface wants the SONG colour here, and sage/olive only as the
// no-artwork fallback.
UIColor *YTMULGArtworkTint(void);

// Declared flush (no leading whitespace) so the C-linkage guard and the
// declaration can be read -- and grepped -- as one block.
BOOL YTMUAppSettingBool(NSString *key, BOOL dflt);
BOOL YTMULGServerAllows(NSString *key);
void YTMUAppSettingsInvalidateCache(void);

#ifdef __cplusplus
}
#endif

// ---------------------------------------------------------------------------
// V1 / V2 coexistence policy. This block is the whole contract; everything
// else in the Liquid Glass V2 stack only reads keys through the helpers here.
//
// The tweak already shipped V1 Liquid Glass:
//   Source/LiquidGlass.xm          master key `liquidGlassEnabled`
//                                  (only hooks YTMMiniPlayerView)
//   Source/FullPlayerLiquidGlass.xm  key `fullPlayerLiquidGlassEnabled`
//                                  (hooks YTMPlayerCarouselCell,
//                                  YTMPlayerControlsView,
//                                  YTMPlayerHeaderView, YTMAVSwitch)
// Both read their key as "on when unset". The V2 stack hooks the SAME classes
// (YTMMiniPlayerView, YTMPlayerHeaderView, YTMPlayerCarouselCell,
// YTMPlayerControlsView), so with both generations live you get two blur
// layers, two corner radii, two artwork cards and two layoutSubviews hooks
// fighting over one view on every layout pass.
//
// Policy, smallest form that cannot produce a stuck state:
//  1. The V2 master key is `liquidGlassV2Enabled`, NOT `liquidGlassEnabled`,
//     so no V2 key ever collides with a V1 key and every key keeps exactly
//     one meaning on every install, old or new. (This renames one V2 key; no
//     V1 key was touched.)
//  2. Legacy styling requires the Liquid Glass master ON and its individual
//     V2 replacement OFF, so the two generations cannot stack.
//  3. The bootstrap fills missing keys without overwriting existing choices.
//     The Liquid Glass master and both V1 keys default OFF. V2 surfaces
//     retain their individual settings when the master is off.
// V1 stays compiled (it is not dead code, it is the fallback). Nothing else in
// the V2 stack may read a key directly, so no copy of a predicate can drift
// away from this policy.
// ---------------------------------------------------------------------------

// Every Liquid Glass key lives in this one dictionary (the whole tweak shares
// it, see Prefs/YTMUltimateSettingsController.m).
// Layout hooks call the predicates below on EVERY layout pass of ~40
// hooked classes. Reading the defaults dictionary (and, in
// YTMULGAvailable, isOperatingSystemAtLeastVersion) per pass turned a
// layout thrash into a watchdog hang (0x8BADF00D, 2026-12-27): the
// sample sat in isOperatingSystemAtLeast under layoutSublayers. Cache
// the dictionary briefly -- settings changes land within half a
// second, layout passes stop paying for them.
static inline NSDictionary *YTMULGPrefsCached(void) {
    static NSDictionary *cached;
    static NSTimeInterval cachedAt;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (!cached || now - cachedAt > 0.5) {
        cached = [[NSUserDefaults standardUserDefaults] dictionaryForKey:@"YTMUltimate"];
        cachedAt = now;
    }
    return cached;
}
static inline BOOL YTMULGPreference(NSString *key, BOOL fallback) {
    id value = YTMULGPrefsCached()[key];
    return value == nil ? fallback : [value boolValue];
}

static inline BOOL YTMULGMasterEnabled(void) {
    return YTMULGPreference(@"liquidGlassV2Enabled", NO);
}

// The tweak's own master switch (row 0 of the main settings page). Every V1 and
// V2 predicate is ANDed with it, so turning the tweak off kills both
// generations.
//
// `ui.tweak` is the REMOTE half of the same switch, and it reads nil on purpose:
// YTMULGServerAllows(nil) is the one call shape that checks the glass master and
// then stops, without looking up a per-surface key (there is no "ui." + "").
// That keeps this header free of a second remote-read helper while still letting
// the server kill the whole stack for one build without spelling out eighteen
// per-surface keys. YTMULGServerAllows is declared in the extern "C" block at
// the top of this header, so this definition can call it here.
static inline BOOL YTMULGTweakEnabled(void) {
    if (![YTMULGPrefsCached()[@"YTMUltimateIsEnabled"] boolValue]) return NO;
    return YTMULGServerAllows(nil);
}

// The whole V2 stack is built on the iOS 13 material system
// (UIBlurEffectStyleSystemChromeMaterialDark, kCACornerCurveContinuous,
// UIVisualEffectView chrome). The Makefile targets 13.0 so this is always
// true in the shipped build; it is checked at runtime anyway so the entry row
// and the V1 gate stay a no-op if the floor ever moves.
static inline BOOL YTMULGAvailable(void) {
    static BOOL available = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSOperatingSystemVersion required = {13, 0, 0};
        available = [[NSProcessInfo processInfo] isOperatingSystemAtLeastVersion:required];
    });
    return available;
}

// One V2 feature switch (used by every V2 file) + the tweak master.
//
// The remote gate LIVES in LyricsCore.x, not here, for two reasons:
//   - it is called on every layout pass of ~40 hooked classes, so the map has
//     to be read through a cache; a static inline in this header would give
//     each of the 15 .xm files its own uncached copy;
//   - the user's local opt-out and the fail-open defaults are policy that must
//     be stated once.
// See YTMULGServerAllows() in Source/LyricsCore.x.
BOOL YTMULGServerAllows(NSString *key);

static inline BOOL YTMULGFeatureEnabled(NSString *v2Key) {
    if (!YTMULGMasterEnabled() || !YTMULGTweakEnabled() || !YTMULGAvailable()) return NO;
    static NSString *const master = @"liquidGlassV2Enabled";
    if (!YTMULGServerAllows(master)) return NO;
    return [v2Key isEqualToString:master] || (YTMULGPreference(v2Key, YES) && YTMULGServerAllows(v2Key));
}

// The V1 counterpart of a V2 key: V1 only runs when its V2 replacement is off.
// This is the gate Source/LiquidGlass.xm and Source/FullPlayerLiquidGlass.xm
// call; a V1 predicate that does not call it can double-apply against V2.
static inline BOOL YTMULGV1Allowed(NSString *v2Key) {
    return YTMULGMasterEnabled() && YTMULGTweakEnabled() && YTMULGAvailable() &&
        YTMULGServerAllows(@"liquidGlassV2Enabled") && !YTMULGPreference(v2Key, YES);
}

// Surface defaults take effect only when the Liquid Glass master is on.
static inline NSDictionary<NSString *, NSNumber *> *YTMULGDefaultPreferences(void) {
    return @{
        @"liquidGlassV2Enabled": @NO,
        @"fullPlayerV2Enabled": @YES,
        @"lyricsV2Enabled": @YES,
        @"queueV2Enabled": @YES,
        @"sheetsV2Enabled": @YES,
        @"homeV2Enabled": @YES,
        @"pivotBarV2Enabled": @YES,
        @"playerSongThemeEnabled": @YES,
        @"wholeAppSongThemeEnabled": @YES,
        @"searchV2Enabled": @YES,
        @"libraryV2Enabled": @YES,
        @"entityPagesV2Enabled": @YES,
        @"albumV2Enabled": @YES,
        @"artistV2Enabled": @YES,
        @"playlistV2Enabled": @YES,
        @"downloadsV2Enabled": @YES,
        @"statusOverlaysV2Enabled": @YES,
        @"globalStatesV2Enabled": @YES,
        @"videoV2Enabled": @YES,
        @"landscapePlayerV2Enabled": @YES,
        @"lyricsProviderAllFetchEnabled": @YES,
        @"materialIntensity": @0.72,
        @"backgroundImageStrength": @0.48,
        @"reduceTransparencyFallbackEnabled": @YES,
        @"reduceGlassMotionEnabled": @YES
    };
}

// The two V1 keys, off by default (see point 3 above). The bootstrap only
// fills keys that are nil, so a user who already turned V1 off keeps that and
// a user who wants the old look back can set these to YES.
static inline NSDictionary<NSString *, NSNumber *> *YTMULGV1DefaultPreferences(void) {
    return @{
        @"liquidGlassEnabled": @NO,
        @"fullPlayerLiquidGlassEnabled": @NO
    };
}

#endif
