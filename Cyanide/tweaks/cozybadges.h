//
//  cozybadges.h
//  Cyanide
//
//  CozyBadges: replace the red notification badge with a sleek label pill
//  under the icon — highlighted/colored label text, optionally replaced by
//  singular/plural notification text (system-wide or per app), with
//  automatic colors taken from the app icon. Original tweak by NoisyFlake
//  (https://github.com/NoisyFlake/CozyBadges), MIT License,
//  Copyright (c) 2023 NoisyFlake. This is a clean reimplementation for
//  Cyanide's RemoteCall model (no code of ours runs in SpringBoard and no
//  upstream code is copied); the MIT notice is reproduced in
//  cozybadges.m. Settings UI must credit NoisyFlake as the original author.
//
//  Mechanism (SpringBoard-autonomous, no pinned session): per collected
//  SBIconView the stock badge is suppressed via iconAccessoryAlpha and a
//  pill UILabel is installed in the label area (text/colors computed at
//  apply time from SBIcon badgeValue/badgeString/displayName). A frozen
//  NSInvocation repair program — fired by a 30 s NSTimer, lock-screen
//  undim, and SBIconControllerIconBadgeVisibilityDidChangeNotification
//  (present in the 27.0.1 SpringBoard binary) — re-asserts badge
//  suppression, pill frame/z-order and label alpha. State lives in a
//  dictionary associated with UIApplication, so stop works from a later
//  session after detach and restores every saved alpha and the accessory
//  view's captured hidden state; a respring discards all of it.
//
//  Known limits of the frozen-program model (documented, not hidden):
//  badge counts that change after apply do not recompute pill text or
//  visibility until the next apply/refresh (the repair program can only
//  re-assert the frozen state); icon views created after apply are not
//  covered until refresh. Re-applying is idempotent and Settings should
//  refresh on session-ready / app foreground. Do not combine with
//  ShyLabels or SBCustomizer Hide Labels: all write iconLabelAlpha.
//

#ifndef cozybadges_h
#define cozybadges_h

#import <stdbool.h>
#import <Foundation/Foundation.h>

typedef struct {
    bool hideLabels;        // hide app labels when there is no badge
    bool enableDock;        // also apply to Dock icons
    bool hideDockLabels;    // hide Dock labels when there is no badge
    bool backgroundEnabled; // pill background (highlight) on/off
    bool backgroundAutoColor; // background color from the app icon
    double backgroundRed, backgroundGreen, backgroundBlue, backgroundAlpha;
    bool textColorEnabled;
    bool textAutoColor;     // text color from the app icon (contrast color
                            // when the background is also auto)
    double textRed, textGreen, textBlue, textAlpha;
    bool textReplacementEnabled;
    // Singular/plural replacement text. "{count}" and "%d" are replaced by
    // the badge count/string. nil = defaults "{count} notification" /
    // "{count} notifications".
    NSString *singularText;
    NSString *pluralText;
    // Per-app overrides: bundleID -> @[singular, plural]; an empty string
    // falls back to the global text for that form. nil = none.
    NSDictionary<NSString *, NSArray<NSString *> *> *perAppText;
    double cornerRadius;    // pill corner radius (<=0 = default 9)
    double fontSize;        // pill font size when no label font is read
                            // (<=0 = default 12)
} CozyBadgesConfig;

// Session must be open. Returns false and changes nothing when no icon
// views can be collected on this build.
bool cozybadges_apply_in_session(CozyBadgesConfig config);
// Idempotent re-apply (recompute badge text/colors, pick up new icons).
bool cozybadges_refresh_in_session(CozyBadgesConfig config);
// Remove pills/timer/observers and restore every saved label/accessory
// alpha and accessory hidden state. Safe when nothing is installed.
bool cozybadges_stop_in_session(void);
void cozybadges_forget_remote_state(void);

#endif /* cozybadges_h */
