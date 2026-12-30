//
//  hidden_probe.m
//  Cyanide
//
//  See hidden_probe.h. Read-only: class lookups, responds checks
//  and bool getters only. No setters, no defaults writes, no
//  MobileGestalt edits (the iPad device-class route that breaks
//  the phone ratio is deliberately not used anywhere here).
//

#import "hidden_probe.h"
#import "remote_objc.h"
#import "../LogTextView.h"

#import <stdio.h>
#import <string.h>

// -1 = class/selector unavailable, 0 = false, 1 = true.
static int hp_class_bool(const char *cls, const char *sel)
{
    uint64_t c = r_class(cls);
    if (!r_is_objc_ptr(c)) return -1;
    if (!r_responds(c, sel)) return -1;
    return (r_msg2_main(c, sel, 0, 0, 0, 0) & 0xff) ? 1 : 0;
}

static int hp_shared_bool(const char *cls, const char *sharedSel,
                          const char *sel)
{
    uint64_t c = r_class(cls);
    if (!r_is_objc_ptr(c) || !r_responds(c, sharedSel)) return -1;
    uint64_t obj = r_msg2_main(c, sharedSel, 0, 0, 0, 0);
    if (!r_is_objc_ptr(obj) || !r_responds(obj, sel)) return -1;
    return (r_msg2_main(obj, sel, 0, 0, 0, 0) & 0xff) ? 1 : 0;
}

static const char *hp_word(int v)
{
    return v < 0 ? "unavailable(responds=0)" : v ? "1" : "0";
}

bool hidden_probe_in_session(void)
{
    // Internal install: the gate for Camera internal settings,
    // prototyped UI and most internal menus.
    int internal = hp_shared_bool("SBPlatformController", "sharedInstance",
                                  "isInternalInstall");
    printf("[HIDDENPROBE] gate isInternalInstall=%s "
           "(0 = internal menus stay closed; Camera internal settings, "
           "prototyped and AppleInternal all hang on this)\n",
           hp_word(internal));

    // Camera Control hardware/feature gates (24A446 class methods).
    int capHW = hp_class_bool("SBCaptureHardwareButton",
                              "deviceSupportsCaptureButton");
    int capFeat = hp_class_bool("SBCaptureHardwareButton",
                                "isCaptureFeatureEnabled");
    printf("[HIDDENPROBE] gate captureButton deviceSupports=%s "
           "featureEnabled=%s\n", hp_word(capHW), hp_word(capFeat));

    // Always-on policy (AOD capability surface in SpringBoard).
    int aod = hp_class_bool("SBBacklightPlatformProvider",
                            "deviceSupportsAlwaysOn");
    printf("[HIDDENPROBE] gate deviceSupportsAlwaysOn=%s\n", hp_word(aod));

    // Feature flags are default-on in the 24A446 plists (619 domains,
    // 4,550 flags, 0 default-off), so they are reported as a fact,
    // not probed per flag: a closed feature here is capability /
    // eligibility / internal-install, not a flag.
    printf("[HIDDENPROBE] fact featureFlags default-on "
           "(619 domains/4550 flags/0 default-off in 24A446 plists); "
           "Campo and CameraCapture Video4K120/SmartCrop flags are "
           "FeatureComplete, so their gates are elsewhere\n");

    printf("[HIDDENPROBE] verdict internal=%s captureHW=%s "
           "captureFeature=%s alwaysOn=%s\n",
           hp_word(internal), hp_word(capHW), hp_word(capFeat),
           hp_word(aod));
    return true;
}
