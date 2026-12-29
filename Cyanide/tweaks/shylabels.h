//
//  shylabels.h
//  Cyanide
//
//  ShyLabels: home-screen icon labels stay hidden at rest, reappear while
//  paging between home-screen pages, and fade out again after a delay.
//  Original tweak by NoisyFlake (https://github.com/NoisyFlake/ShyLabels),
//  MIT License, Copyright (c) NoisyFlake. This is a clean reimplementation
//  for Cyanide's RemoteCall model (no code of ours runs in SpringBoard and
//  no upstream code is copied); the MIT notice is reproduced in
//  shylabels.m. Settings UI must credit NoisyFlake as the original author.
//
//  Mechanism (SpringBoard-autonomous, no pinned session): a frozen
//  NSInvocation program sets every collected SBIconView's iconLabelAlpha
//  back to its saved value and (re)schedules a delayed fade-out program;
//  that show program is registered as an extra target of the home-screen
//  scroll view's own pan gesture recognizer, so it fires on scroll
//  begin/change/end without replacing any SpringBoard delegate. A 30 s
//  repair timer and lock-screen dim/undim observers re-assert the hidden
//  state. Everything lives in a state dictionary associated with
//  UIApplication, so stop works from a later session after detach; a
//  respring discards all of it.
//
//  Known limits of the frozen-program model (documented, not hidden):
//  icon views created after apply (new page, newly installed app) are not
//  in the program until the next apply/refresh; re-applying is idempotent
//  and Settings should refresh on session-ready. Do not combine with
//  CozyBadges' label handling or SBCustomizer Hide Labels: all three write
//  iconLabelAlpha and will fight.
//

#ifndef shylabels_h
#define shylabels_h

#import <stdbool.h>
#import <Foundation/Foundation.h>

typedef struct {
    double hideDelay;     // seconds after the last scroll movement before
                          // labels fade out (<=0 = default 1.0, max 30)
    double fadeDuration;  // fade-out duration in seconds (0 = instant,
                          // <0 = default 0.25, max 2)
    bool applyToDock;     // also shy the Dock icons' labels (stock Dock has
                          // no labels; only matters with Dock Labels on)
} ShyLabelsConfig;

// Session must be open. Returns false and changes nothing when the
// home-screen scroll view / pan recognizer or SBIconView label alpha
// cannot be reached on this build.
bool shylabels_apply_in_session(ShyLabelsConfig config);
// Idempotent re-apply (pick up icon views created since the last apply).
bool shylabels_refresh_in_session(ShyLabelsConfig config);
// Remove the pan target, timers and observers and restore every saved
// iconLabelAlpha. Safe when nothing is installed.
bool shylabels_stop_in_session(void);
void shylabels_forget_remote_state(void);

#endif /* shylabels_h */
