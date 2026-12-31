//
//  app_switcher.m
//  Cyanide
//

#import "app_switcher.h"
#import "remote_objc.h"
#import "../LogTextView.h"   // mirror printf into the chain log

#import <Foundation/Foundation.h>
#import <stdio.h>

// The switcher's owner and its delete-by-bundle selector. iOS 16+ (the
// deployment floor) keeps the switcher model on
// SBMainSwitcherControllerCoordinator; the pre-16 view-controller class
// and the non-underscore delete selector (no such method in 24A446)
// were dead candidates and were removed.
static const char *const kSwitcherClass = "SBMainSwitcherControllerCoordinator";
static const char *const kDeleteSelector = "_deleteAppLayoutsMatchingBundleIdentifier:";

ASRemovalResult appswitcher_schedule_remove_in_session(const char *bundleID, double delaySeconds)
{
    if (!bundleID || !bundleID[0]) return ASRemovalNotScheduled;
    // +sharedInstance blocked on heavy init on iOS 26 (see killallapps.m).
    // iOS 27 has +sharedInstanceIfExists, which only returns the live one.
    NSInteger major = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
    if (major == 26) {
        printf("[SWITCHER] card removal not supported on iOS 26\n");
        return ASRemovalNotScheduled;
    }
    const char *accessor = major >= 27 ? "sharedInstanceIfExists" : "sharedInstance";

    uint64_t owner = 0;
    const char *deleteSel = NULL;
    uint64_t cls = r_class(kSwitcherClass);
    if (r_is_objc_ptr(cls) && r_responds(cls, accessor)) {
        uint64_t inst = r_msg2_main(cls, accessor, 0, 0, 0, 0);
        if (r_is_objc_ptr(inst) && r_responds(inst, kDeleteSelector)) {
            owner = inst;
            deleteSel = kDeleteSelector;
            printf("[SWITCHER] using -[%s %s]\n", kSwitcherClass, deleteSel);
        }
    }
    if (!deleteSel) {
        printf("[SWITCHER] no delete-by-bundle selector found; card left in place\n");
        return ASRemovalNotScheduled;
    }

    uint64_t bid = r_nsstr_retained(bundleID);
    uint64_t sel = r_sel(deleteSel);
    if (!r_is_objc_ptr(bid) || !sel) {
        if (r_is_objc_ptr(bid)) r_release(bid);
        return ASRemovalNotScheduled;
    }
    // Must be sent on SpringBoard's main thread: afterDelay: schedules on the
    // calling thread's run loop, and our synthetic call thread has none.
    // performSelector:withObject:afterDelay: retains owner and argument until
    // it fires, so our reference can go right away.
    double delay = delaySeconds;
    r_msg2_main_raw(owner, "performSelector:withObject:afterDelay:",
                    &sel, sizeof(sel), &bid, sizeof(bid), &delay, sizeof(delay), NULL, 0);
    // A lost result doesn't mean "not scheduled": SpringBoard may already
    // have armed the timer before the return got lost.
    ASRemovalResult r = r_last_main_ok() ? ASRemovalScheduled : ASRemovalUnknown;
    r_release(bid);
    printf("[SWITCHER] card removal for %s %s (in %.2fs)\n", bundleID,
           r == ASRemovalScheduled ? "scheduled" : "result UNKNOWN (treated as scheduled)", delaySeconds);
    return r;
}
