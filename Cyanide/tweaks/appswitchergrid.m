//
//  appswitchergrid.m
//  Cyanide
//

#import "appswitchergrid.h"
#import "remote_objc.h"
#import "../TaskRop/RemoteCall.h"
#import "../LogTextView.h"
#import <stdio.h>

// Manually flip to true when collecting detailed App Switcher Grid logs.
static const bool kAppSwitcherGridDebugLogging = false;

#define ASG_DEBUG_LOG(fmt, ...) do { \
    if (kAppSwitcherGridDebugLogging) log_user(fmt, ##__VA_ARGS__); \
} while (0)

static uint64_t gASGSwitcherStyleMethod = 0;
static uint64_t gASGOriginalSwitcherStyleImp = 0;
static bool gASGApplied = false;

static uint64_t asg_instance_method(uint64_t cls, uint64_t sel)
{
    if (!r_is_objc_ptr(cls) || sel == 0) return 0;
    return r_dlsym_call(R_TIMEOUT, "class_getInstanceMethod",
                        cls, sel, 0, 0, 0, 0, 0, 0);
}

static double asg_double(uint64_t obj, const char *sel)
{
    double value = -1;
    if (r_is_objc_ptr(obj) && r_responds(obj, sel))
        r_msg2_main_struct_ret(obj, sel, &value, sizeof(value),
                               NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    return value;
}

// Diag-read the grid/deck metrics on SBAppSwitcherSettings
// (gridSwitcherPageScale, the four grid spacings, deckSwitcherPageScale
// -- all Td, writable, 24A446). Read-only on purpose: no confirmed
// phone-width target values or settings surface exist yet, and writing
// invented iPad metrics is the half-applied risk. This log is the
// measurement a later write (with captured originals + restore) needs.
// Route matches stage_manager: _switcherController.settings, with
// SBDefaults.appSwitcherSettings as fallback.
static void asg_diag_grid_metrics(void)
{
    uint64_t appCls = r_class("UIApplication");
    uint64_t app = r_is_objc_ptr(appCls)
        ? r_msg2_main(appCls, "sharedApplication", 0, 0, 0, 0) : 0;
    uint64_t switcher = r_is_objc_ptr(app) && r_responds(app, "_switcherController")
        ? r_msg2_main(app, "_switcherController", 0, 0, 0, 0) : 0;
    uint64_t settings = r_is_objc_ptr(switcher) && r_responds(switcher, "settings")
        ? r_msg2_main(switcher, "settings", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(settings)) {
        uint64_t defaultsCls = r_class("SBDefaults");
        uint64_t defaults = r_is_objc_ptr(defaultsCls) &&
            r_responds(defaultsCls, "localDefaults")
            ? r_msg2_main(defaultsCls, "localDefaults", 0, 0, 0, 0) : 0;
        if (r_is_objc_ptr(defaults) && r_responds(defaults, "appSwitcherSettings"))
            settings = r_msg2_main(defaults, "appSwitcherSettings", 0, 0, 0, 0);
    }
    printf("[ASG] diag: settings=0x%llx gridPageScale=%.4f deckPageScale=%.4f "
           "gridHSpacingP=%.2f gridHSpacingL=%.2f "
           "gridVSpacingP=%.2f gridVSpacingL=%.2f\n",
           (unsigned long long)settings,
           asg_double(settings, "gridSwitcherPageScale"),
           asg_double(settings, "deckSwitcherPageScale"),
           asg_double(settings, "gridSwitcherHorizontalInterpageSpacingPortrait"),
           asg_double(settings, "gridSwitcherHorizontalInterpageSpacingLandscape"),
           asg_double(settings, "gridSwitcherVerticalNaturalSpacingPortrait"),
           asg_double(settings, "gridSwitcherVerticalNaturalSpacingLandscape"));
}

bool appswitchergrid_apply_in_session(void)
{
    uint64_t settingsCls = r_class("SBAppSwitcherSettings");
    uint64_t deckModifierCls = r_class("SBDeckSwitcherModifier");
    uint64_t switcherStyleSel = r_sel("switcherStyle");
    uint64_t dockUpdateModeSel = r_sel("dockUpdateMode");

    if (!r_is_objc_ptr(settingsCls) ||
        !r_is_objc_ptr(deckModifierCls) ||
        switcherStyleSel == 0 ||
        dockUpdateModeSel == 0) {
        printf("[ASG] missing classes/selectors settings=0x%llx deck=0x%llx switcherStyle=0x%llx dockUpdateMode=0x%llx\n",
               settingsCls, deckModifierCls, switcherStyleSel, dockUpdateModeSel);
        log_user("[ASG] Grid App Switcher is not available on this SpringBoard build.\n");
        return false;
    }

    uint64_t switcherStyleMethod = asg_instance_method(settingsCls, switcherStyleSel);
    uint64_t dockUpdateModeMethod = asg_instance_method(deckModifierCls, dockUpdateModeSel);
    if (!switcherStyleMethod || !dockUpdateModeMethod) {
        printf("[ASG] missing methods switcherStyle=0x%llx dockUpdateMode=0x%llx\n",
               switcherStyleMethod, dockUpdateModeMethod);
        log_user("[ASG] Grid App Switcher methods were not found.\n");
        return false;
    }

    asg_diag_grid_metrics();

    uint64_t return2Imp = r_dlsym_call(R_TIMEOUT, "method_getImplementation",
                                       dockUpdateModeMethod, 0, 0, 0, 0, 0, 0, 0);
    if (!return2Imp) {
        printf("[ASG] dockUpdateMode IMP unavailable\n");
        log_user("[ASG] Could not resolve the grid switcher implementation.\n");
        return false;
    }

    if (!gASGOriginalSwitcherStyleImp || gASGSwitcherStyleMethod != switcherStyleMethod) {
        uint64_t currentImp = r_dlsym_call(R_TIMEOUT, "method_getImplementation",
                                           switcherStyleMethod, 0, 0, 0, 0, 0, 0, 0);
        if (currentImp == return2Imp) {
            // Still on from before Cyanide was closed. The stock one is not
            // known here, so nothing is kept to "restore" by mistake.
            log_user("[ASG] Grid App Switcher is already on. Respring restores stock.\n");
            return true;
        }
        gASGOriginalSwitcherStyleImp = currentImp;
        gASGSwitcherStyleMethod = switcherStyleMethod;
    }
    if (!gASGOriginalSwitcherStyleImp) {
        printf("[ASG] original switcherStyle IMP unavailable\n");
        log_user("[ASG] Could not save the original App Switcher style.\n");
        return false;
    }

    uint64_t oldImp = r_dlsym_call(R_TIMEOUT, "method_setImplementation",
                                   switcherStyleMethod, return2Imp, 0, 0, 0, 0, 0, 0);
    if (!oldImp) {
        printf("[ASG] method_setImplementation failed\n");
        log_user("[ASG] Failed to enable Grid App Switcher.\n");
        return false;
    }

    gASGApplied = true;
    printf("[ASG] switcherStyle method=0x%llx original=0x%llx grid=0x%llx old=0x%llx\n",
           switcherStyleMethod, gASGOriginalSwitcherStyleImp, return2Imp, oldImp);
    ASG_DEBUG_LOG("[ASG][DEBUG] switcherStyle method=0x%llx original=0x%llx grid=0x%llx old=0x%llx\n",
                  switcherStyleMethod, gASGOriginalSwitcherStyleImp, return2Imp, oldImp);
    log_user("[ASG] Grid App Switcher enabled. Respring restores stock.\n");
    return true;
}

bool appswitchergrid_stop_in_session(void)
{
    if (!gASGSwitcherStyleMethod || !gASGOriginalSwitcherStyleImp) {
        gASGApplied = false;
        return false;
    }

    uint64_t oldImp = r_dlsym_call(R_TIMEOUT, "method_setImplementation",
                                   gASGSwitcherStyleMethod,
                                   gASGOriginalSwitcherStyleImp,
                                   0, 0, 0, 0, 0, 0);
    bool ok = oldImp != 0;
    printf("[ASG] restore switcherStyle method=0x%llx original=0x%llx old=0x%llx ok=%d\n",
           gASGSwitcherStyleMethod, gASGOriginalSwitcherStyleImp, oldImp, ok);
    gASGApplied = false;
    if (ok) {
        log_user("[ASG] Stock App Switcher style restored for this SpringBoard session.\n");
    } else {
        log_user("[ASG] Restore did not complete; respring will restore stock App Switcher.\n");
    }
    return ok;
}

void appswitchergrid_forget_remote_state(void)
{
    gASGSwitcherStyleMethod = 0;
    gASGOriginalSwitcherStyleImp = 0;
    gASGApplied = false;
}
