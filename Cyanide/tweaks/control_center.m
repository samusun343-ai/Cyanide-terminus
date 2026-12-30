//
//  control_center.m
//  Cyanide
//
//  See control_center.h.
//

#import "control_center.h"
#import "remote_objc.h"
#import "../LogTextView.h"

#import <stdio.h>
#import <unistd.h>

// Same route sb_materials uses on iOS 27: UIApplication ->
// windowSceneManager -> embeddedDisplayWindowScene ->
// controlCenterController. sharedInstanceIfExists does not exist
// on 27's SBControlCenterController and is only a guarded legacy
// fallback.
static uint64_t cc_controller(void)
{
    uint64_t appCls = r_class("UIApplication");
    uint64_t app = r_is_objc_ptr(appCls)
        ? r_msg2_main(appCls, "sharedApplication", 0, 0, 0, 0) : 0;
    uint64_t manager = r_is_objc_ptr(app) &&
        r_responds_main(app, "windowSceneManager")
        ? r_msg2_main(app, "windowSceneManager", 0, 0, 0, 0) : 0;
    uint64_t scene = r_is_objc_ptr(manager) &&
        r_responds_main(manager, "embeddedDisplayWindowScene")
        ? r_msg2_main(manager, "embeddedDisplayWindowScene", 0, 0, 0, 0)
        : 0;
    uint64_t cc = r_is_objc_ptr(scene) &&
        r_responds_main(scene, "controlCenterController")
        ? r_msg2_main(scene, "controlCenterController", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(cc)) {
        uint64_t ccCls = r_class("SBControlCenterController");
        cc = r_is_objc_ptr(ccCls) &&
            r_responds_main(ccCls, "sharedInstanceIfExists")
            ? r_msg2_main(ccCls, "sharedInstanceIfExists", 0, 0, 0, 0)
            : 0;
    }
    return cc;
}

static int cc_bool(uint64_t obj, const char *sel)
{
    if (!r_is_objc_ptr(obj) || !r_responds_main(obj, sel)) return -1;
    return (r_msg2_main(obj, sel, 0, 0, 0, 0) & 0xff) ? 1 : 0;
}

static void cc_diag(uint64_t cc, const char *when)
{
    uint64_t window = r_is_objc_ptr(cc) && r_responds_main(cc, "window")
        ? r_msg2_main(cc, "window", 0, 0, 0, 0) : 0;
    uint64_t vc = r_is_objc_ptr(cc) &&
        r_responds_main(cc, "viewController")
        ? r_msg2_main(cc, "viewController", 0, 0, 0, 0) : 0;
    char vcClass[128] = {0};
    if (r_is_objc_ptr(vc)) {
        uint64_t cls = r_msg2_main(vc, "class", 0, 0, 0, 0);
        if (r_is_objc_ptr(cls) && r_responds_main(cls, "description")) {
            uint64_t desc = r_msg2_main(cls, "description", 0, 0, 0, 0);
            if (r_is_objc_ptr(desc))
                r_read_nsstring(desc, vcClass, sizeof(vcClass));
        }
    }
    printf("[CC] diag: %s controller=0x%llx isVisible=%d "
           "isPresented=%d isPresentedOrDismissing=%d window=0x%llx "
           "viewController=%s\n",
           when, (unsigned long long)cc,
           cc_bool(cc, "isVisible"), cc_bool(cc, "isPresented"),
           cc_bool(cc, "isPresentedOrDismissing"),
           (unsigned long long)window,
           vcClass[0] ? vcClass : "?");
}

bool control_center_set_presented_in_session(bool present)
{
    uint64_t cc = cc_controller();
    cc_diag(cc, "before");
    if (!r_is_objc_ptr(cc)) {
        log_user("[CC] SBControlCenterController not found via the "
                 "window scene; nothing was changed.\n");
        return false;
    }
    const char *sel = present ? "presentAnimated:" : "dismissAnimated:";
    if (!r_responds_main(cc, sel)) {
        log_user("[CC] %s not available on the controller; nothing "
                 "was changed.\n", sel);
        return false;
    }
    r_msg2_main(cc, sel, 1, 0, 0, 0);
    // Presentation animates; give it a bounded moment, then judge
    // by the controller's own state, not by "sent".
    int state = -1;
    for (int i = 0; i < 10; i++) {
        usleep(100000);
        state = cc_bool(cc, present ? "isPresented" : "isVisible");
        if (present ? state == 1 : state == 0) break;
    }
    cc_diag(cc, "after");
    bool ok = present ? state == 1 : state == 0;
    log_user("[CC] Control Center %s: %s (state=%d).\n",
             present ? "present" : "dismiss",
             ok ? "done" : "did not reach the requested state",
             state);
    return ok;
}
