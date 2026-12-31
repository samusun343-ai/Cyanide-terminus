//
//  stage_manager.m
//  Cyanide
//
//  See stage_manager.h. Gate map (24A446 IMP-verified):
//   1. SBPlatformController._medusaCapabilities (+0x28): 0=none,
//      1=pinned, 2=floating. isMedusaCapable == caps != 0;
//      SBWindowScene.supportsMultitasking derives from it.
//   2. ___FlexibleWindowingUIStorage / ___ChamoisWindowingUIStorage
//      bytes: 0=uninitialized, 2=false, 3=true (the only values
//      __SBFFeatureAvailabilityComputeBool and the SBFTestWith*
//      helpers ever write; SBFIs*Available reads 0=recompute,
//      2=false, anything else true, so 1 would work but is not a
//      stock state). Flexible default is os_feature_enabled(...)
//      && EffectiveDeviceClass==2; Chamois has no device check.
//   3. SBAppSwitcherDefaults medusaMultitaskingEnabled /
//      chamoisWindowingEnabled.
//   4. SBSwitcherController._generateWindowManagementContext picks
//      baseStyle 0=SingleApp / 1=Flexible; _handleMultitasking-
//      EnablementChange is the regeneration trigger.
//  FloatingDock (G6): its factory re-checks idiom/device class and
//  returns nil on iPhone, but the factory's own create path
//  (alloc/initWithWindowScene:homeScreenContextProvider:
//  applicationController: + _configure... + additional set) has no
//  such gate; floatingdock.m replicates it. Stage Manager creates
//  the dock if absent and owns its restore; a separately enabled
//  dock is left alone.
//  Stock form (24A446 IMP-verified 2026-12-30): a real iPad has
//  chamoisWindowingEnabled=NO but the Chamois feature storage byte
//  is NOT off: _ChamoisWindowingUIDefaultValueFunction is only
//  os_feature_enabled(ChamoisWindowingUI/LivingOn/...) with no
//  device-class check, while _FlexibleWindowingUIDefaultValue-
//  Function additionally requires EffectiveDeviceClass==2. So the
//  only non-stock writes are caps=2, Flexible storage=3 and
//  medusaMultitaskingEnabled=YES; chamoisWindowingEnabled=NO is
//  the stock preference and the Chamois storage byte is left
//  untouched. (4a22f6d forced that byte to 2=false, which is not
//  a stock state; the next measurement was total unresponsiveness.
//  _generateWindowManagementContext itself only consults
//  SBFIsFlexibleWindowingUIAvailable for baseStyle, so the byte
//  was never needed for Flexible.) Enable/disable are staged so
//  intermediate states stay SingleApp, regeneration happens at
//  most once and only if the context is not already in the target
//  state (defaults setters may fire _multitaskingEnablement-
//  Observer synchronously), every write is read back, and a
//  failed verification rolls back to the saved originals instead
//  of leaving a half-applied state.
//

#import "stage_manager.h"
#import "floatingdock.h"
#import "remote_objc.h"
#import "../LogTextView.h"
#import "../TaskRop/RemoteCall.h"

#import <stdio.h>
#import <string.h>
#import <Foundation/Foundation.h>

static uint64_t sm_app(void)
{
    uint64_t cls = r_class("UIApplication");
    if (!r_is_objc_ptr(cls)) return 0;
    uint64_t app = r_msg2_main(cls, "sharedApplication", 0, 0, 0, 0);
    return r_is_objc_ptr(app) ? app : 0;
}

static uint64_t sm_assoc_get(uint64_t owner, const char *keyName)
{
    uint64_t key = r_sel(keyName);
    if (!r_is_objc_ptr(owner) || !key) return 0;
    uint64_t value = r_dlsym_call(R_TIMEOUT, "objc_getAssociatedObject",
                                  owner, key, 0, 0, 0, 0, 0, 0);
    return r_is_objc_ptr(value) ? value : 0;
}

static void sm_assoc_set(uint64_t owner, const char *keyName, uint64_t value)
{
    uint64_t key = r_sel(keyName);
    if (!r_is_objc_ptr(owner) || !key) return;
    r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject",
                 owner, key, value, 1 /* RETAIN_NONATOMIC */, 0, 0, 0, 0);
}

static uint64_t sm_dict_get_num(uint64_t dict, const char *keyName,
                                bool *found)
{
    *found = false;
    if (!r_is_objc_ptr(dict)) return 0;
    uint64_t key = r_nsstr_retained(keyName);
    if (!r_is_objc_ptr(key)) return 0;
    uint64_t value = r_msg2_main(dict, "objectForKey:", key, 0, 0, 0);
    r_msg2(key, "release", 0, 0, 0, 0);
    if (!r_is_objc_ptr(value) || !r_responds(value, "longLongValue"))
        return 0;
    *found = true;
    return r_msg2_main(value, "longLongValue", 0, 0, 0, 0);
}

static void sm_dict_set_num(uint64_t dict, const char *keyName, uint64_t num)
{
    if (!r_is_objc_ptr(dict)) return;
    uint64_t key = r_nsstr_retained(keyName);
    uint64_t numCls = r_class("NSNumber");
    uint64_t value = r_is_objc_ptr(numCls)
        ? r_msg2_main(numCls, "numberWithLongLong:", num, 0, 0, 0) : 0;
    if (r_is_objc_ptr(key) && r_is_objc_ptr(value))
        r_msg2_main(dict, "setObject:forKey:", value, key, 0, 0);
    if (r_is_objc_ptr(key)) r_msg2(key, "release", 0, 0, 0, 0);
}

static void sm_dict_set_double(uint64_t dict, const char *keyName, double v)
{
    if (!r_is_objc_ptr(dict)) return;
    uint64_t key = r_nsstr_retained(keyName);
    uint64_t numCls = r_class("NSNumber");
    uint64_t value = 0;
    if (r_is_objc_ptr(numCls) && r_responds(numCls, "numberWithDouble:"))
        r_msg2_main_struct_ret(numCls, "numberWithDouble:", &value,
                               sizeof(value), &v, sizeof(v),
                               NULL, 0, NULL, 0, NULL, 0);
    if (r_is_objc_ptr(key) && r_is_objc_ptr(value))
        r_msg2_main(dict, "setObject:forKey:", value, key, 0, 0);
    if (r_is_objc_ptr(key)) r_msg2(key, "release", 0, 0, 0, 0);
}

static double sm_dict_get_double(uint64_t dict, const char *keyName,
                                 bool *found)
{
    *found = false;
    if (!r_is_objc_ptr(dict)) return 0;
    uint64_t key = r_nsstr_retained(keyName);
    if (!r_is_objc_ptr(key)) return 0;
    uint64_t value = r_msg2_main(dict, "objectForKey:", key, 0, 0, 0);
    r_msg2(key, "release", 0, 0, 0, 0);
    if (!r_is_objc_ptr(value) || !r_responds(value, "doubleValue"))
        return 0;
    double v = 0;
    if (!r_msg2_main_struct_ret(value, "doubleValue", &v, sizeof(v),
                                NULL, 0, NULL, 0, NULL, 0, NULL, 0))
        return 0;
    *found = true;
    return v;
}

// Storage byte addresses. The previous route called dlsym itself
// through r_dlsym_call, which resolves the function name in the
// local shared cache; "dlsym" is not in that cache, so every call
// failed with "general-session:call-name was not in the expected
// local shared cache" and the address came back 0 (user measurement
// 2026-12-30 16:11 JST: addr=0x0, write=0, enable FAILED, rollback
// worked). Instead: anchor on a SpringBoardFoundation class method
// IMP whose unslid cache address is known from the 24A446 binary,
// derive the shared-cache slide, and add it to the storage byte's
// unslid address (same image, same cache). The byte value is
// validated ({0,2,3} are the only stock states) before any write
// trusts the address.
static uint64_t sm_cache_slide(void)
{
    static uint64_t slide = 0;
    static bool tried = false;
    if (tried) return slide;
    tried = true;
    uint64_t cls = r_class("SBFTestUtilities");
    uint64_t sel = r_sel("isRunningXCTest");
    if (!r_is_objc_ptr(cls) || !sel ||
        !r_responds(cls, "methodForSelector:"))
        return 0;
    uint64_t rawImp = r_msg2_main(cls, "methodForSelector:", sel, 0, 0, 0);
    // The returned IMP is tagged in the high bits (user measurement
    // 2026-12-30 16:30 JST: raw 0x4801d791dbec, whose low bits are
    // the real cache address 0x1d791dbec). Cache addresses live
    // below 2^36, so untag to 36 bits before deriving the slide;
    // a 48-bit mask left the tag in and produced slide
    // 0x48001c2dc000, an unreadable storage address.
    uint64_t imp = rawImp & 0x0000000FFFFFFFFFULL;
    const uint64_t anchorUnslid = 0x1bb641becULL; // +[SBFTestUtilities isRunningXCTest]
    if (imp <= anchorUnslid) return 0;
    uint64_t candidate = imp - anchorUnslid;
    printf("[STAGEMGR] diag: anchor IMP raw=0x%llx untagged=0x%llx "
           "slide=0x%llx\n",
           (unsigned long long)rawImp, (unsigned long long)imp,
           (unsigned long long)candidate);
    if (candidate & 0x3FFF) return 0; // cache slide is page-aligned
    if (candidate >= 0x80000000ULL) return 0; // implausible slide
    slide = candidate;
    return slide;
}

static uint64_t sm_symbol(const char *name)
{
    uint64_t unslid = 0;
    if (!strcmp(name, "___FlexibleWindowingUIStorage"))
        unslid = 0x1e5802f5dULL;
    else if (!strcmp(name, "___ChamoisWindowingUIStorage"))
        unslid = 0x1e5802f61ULL;
    else if (!strcmp(name, "___SlideOverStorage"))
        // _SBFIsSlideOverAvailable (0x1bb658a94): storage byte at
        // 0x1e58034a3, default function (0x1bb658af8) is exactly
        // EffectiveDeviceClass==2. Split View has no feature byte:
        // it is a Flexible arrangement (SBSplitResizeWindowing-
        // Modifier), so Flexible + half-width grid is its stock
        // route; Slide Over additionally needs this byte.
        unslid = 0x1e58034a3ULL;
    else
        return 0;
    uint64_t slide = sm_cache_slide();
    if (!slide) return 0;
    uint64_t addr = unslid + slide;
    unsigned char byte = 0xFF;
    if (!remote_read(addr, &byte, 1) ||
        (byte != 0 && byte != 2 && byte != 3)) {
        printf("[STAGEMGR] diag: %s addr=0x%llx byte=%u not a stock "
               "state; refusing address\n", name,
               (unsigned long long)addr, byte);
        return 0;
    }
    return addr;
}

static uint64_t sm_platform_controller(void)
{
    uint64_t cls = r_class("SBPlatformController");
    if (!r_is_objc_ptr(cls) || !r_responds(cls, "sharedInstance")) return 0;
    uint64_t pc = r_msg2_main(cls, "sharedInstance", 0, 0, 0, 0);
    return r_is_objc_ptr(pc) ? pc : 0;
}

static uint64_t sm_app_switcher_defaults(void)
{
    uint64_t cls = r_class("SBDefaults");
    if (!r_is_objc_ptr(cls) || !r_responds(cls, "localDefaults")) return 0;
    uint64_t defaults = r_msg2_main(cls, "localDefaults", 0, 0, 0, 0);
    if (!r_is_objc_ptr(defaults) ||
        !r_responds(defaults, "appSwitcherDefaults")) return 0;
    uint64_t asd = r_msg2_main(defaults, "appSwitcherDefaults", 0, 0, 0, 0);
    return r_is_objc_ptr(asd) ? asd : 0;
}

static void sm_diag_context(const char *when)
{
    uint64_t app = sm_app();
    uint64_t switcher = 0;
    if (r_is_objc_ptr(app) && r_responds(app, "_switcherController"))
        switcher = r_msg2_main(app, "_switcherController", 0, 0, 0, 0);
    uint64_t context = r_is_objc_ptr(switcher) &&
                       r_responds(switcher, "windowManagementContext")
        ? r_msg2_main(switcher, "windowManagementContext", 0, 0, 0, 0) : 0;
    uint64_t baseStyle = r_is_objc_ptr(context) &&
                         r_responds(context, "baseStyle")
        ? r_msg2_main(context, "baseStyle", 0, 0, 0, 0) : 0;
    uint64_t flexible = r_is_objc_ptr(context) &&
                        r_responds(context, "isFlexibleWindowingEnabled")
        ? r_msg2_main(context, "isFlexibleWindowingEnabled", 0, 0, 0, 0) : 0;
    printf("[STAGEMGR] diag: %s switcher=0x%llx context=0x%llx "
           "baseStyle=%llu flexible=%llu\n", when,
           (unsigned long long)switcher, (unsigned long long)context,
           (unsigned long long)baseStyle, (unsigned long long)flexible);
}

static void sm_regenerate_context(void)
{
    uint64_t app = sm_app();
    uint64_t switcher = 0;
    if (r_is_objc_ptr(app) && r_responds(app, "_switcherController"))
        switcher = r_msg2_main(app, "_switcherController", 0, 0, 0, 0);
    if (r_is_objc_ptr(switcher) &&
        r_responds(switcher, "_handleMultitaskingEnablementChange")) {
        r_msg2_main(switcher, "_handleMultitaskingEnablementChange",
                    0, 0, 0, 0);
        printf("[STAGEMGR] diag: _handleMultitaskingEnablementChange sent\n");
    } else {
        printf("[STAGEMGR] diag: switcher regeneration trigger missing\n");
    }
}


static uint64_t sm_call(uint64_t obj, const char *sel)
{
    return r_is_objc_ptr(obj) && r_responds(obj, sel)
        ? r_msg2_main(obj, sel, 0, 0, 0, 0) : 0;
}

static unsigned sm_byte(const char *name)
{
    uint64_t addr = sm_symbol(name);
    unsigned char byte = 0xFF;
    if (addr) remote_read(addr, &byte, 1);
    return byte;
}

// All seven pad gates in one line, before and after, so a single
// measurement shows exactly where enablement stops:
//  G1 caps/isMedusaCapable  G2 windowScene.supportsMultitasking
//  G3 feature storage bytes G4 appSwitcher defaults
//  G5 context baseStyle     G6 FloatingDock supported (not bypassed)
//  G7 per-app medusa (sampled via switcher isMedusaCapable)
static double sm_double(uint64_t obj, const char *sel)
{
    double value = -1;
    if (r_is_objc_ptr(obj) && r_responds(obj, sel))
        r_msg2_main_struct_ret(obj, sel, &value, sizeof(value),
                               NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    return value;
}

static void sm_class_name(uint64_t obj, char *out, size_t outLen)
{
    if (outLen) out[0] = 0;
    if (!r_is_objc_ptr(obj)) return;
    uint64_t namePtr = r_dlsym_call(R_TIMEOUT, "object_getClassName",
                                    obj, 0, 0, 0, 0, 0, 0, 0);
    if (namePtr) remote_read(namePtr, out, outLen - 1);
}

// 24A446: switcherViewController is SBSwitcherViewController wrapper
// (12 methods); fluid is SBSwitcherController.contentViewController.
// Fall back to wrapper only if it responds to fluid selectors.
static uint64_t sm_fluid(void)
{
    uint64_t switcher = sm_call(sm_app(), "_switcherController");
    uint64_t fluid = sm_call(switcher, "contentViewController");
    if (r_is_objc_ptr(fluid) && r_responds(fluid, "liveContentOverlays"))
        return fluid;
    uint64_t wrapper = sm_call(switcher, "switcherViewController");
    if (r_is_objc_ptr(wrapper) && r_responds(wrapper, "liveContentOverlays"))
        return wrapper;
    return r_is_objc_ptr(fluid) ? fluid : wrapper;
}

static uint64_t sm_windowing_settings(void)
{
    uint64_t switcher = sm_call(sm_app(), "_switcherController");
    uint64_t settings = sm_call(switcher, "settings");
    if (!r_is_objc_ptr(settings)) {
        uint64_t defaultsCls = r_class("SBDefaults");
        uint64_t defaults = r_is_objc_ptr(defaultsCls)
            ? sm_call(defaultsCls, "localDefaults") : 0;
        if (r_is_objc_ptr(defaults))
            settings = sm_call(defaults, "appSwitcherSettings");
    }
    return r_is_objc_ptr(settings)
        ? sm_call(settings, "windowingSettings") : 0;
}

static void sm_set_double(uint64_t obj, const char *name, double v)
{
    char setter[128];
    snprintf(setter, sizeof(setter), "set%c%s:",
             name[0] - 'a' + 'A', name + 1);
    if (!r_is_objc_ptr(obj) || !r_responds(obj, setter)) return;
    uint64_t ret = 0;
    r_msg2_main_struct_ret(obj, setter, &ret, sizeof(ret),
                           &v, sizeof(v), NULL, 0, NULL, 0, NULL, 0);
}

static void sm_set_float(uint64_t obj, const char *name, float v)
{
    char setter[128];
    snprintf(setter, sizeof(setter), "set%c%s:",
             name[0] - 'a' + 'A', name + 1);
    if (!r_is_objc_ptr(obj) || !r_responds(obj, setter)) return;
    uint64_t ret = 0;
    r_msg2_main_struct_ret(obj, setter, &ret, sizeof(ret),
                           &v, sizeof(v), NULL, 0, NULL, 0, NULL, 0);
}

// Phone-appropriate Flexible geometry (user measurement 2026-12-30
// 16:40-16:43 JST: stable but windows near-fullscreen, overlapping,
// square outline, no top controls; "not appropriate"). Stock
// windowing defaults are iPad-sized: minimum window width leaves
// only a near-fullscreen grid step at Phone width, so every window
// opens huge and overlaps. Scale the minimums to the actual screen
// so the grid gains half-width (Split View two-up) and shorter
// steps, keep corners rounded, put the three-dots/window controls
// inside the window, and forbid true-maximize. Split View and
// Slide Over are arrangements inside Flexible in 27.0.1 (baseStyle
// has only SingleApp/Flexible; SBSplitResize/SBStashSlideOver
// modifiers exist), so strip+dock stay visible as their entry.
// Originals are saved once and restored on disable.

// Configuration cache invalidation (full-IPSW audit 2026-12-30):
// SBSwitcherWindowingSettings caches the built configuration in
// _cachedWindowingConfiguration (+0x30, 24A446 class-dump), keyed by
// bounds/orientation/dock/status/prototyping/strip-dock/context.
// Settings writes alone therefore never rebuilt size/grid/corner
// values. Clear the cache (releasing the old object) so the next
// windowingConfiguration call rebuilds from current settings.
static void sm_invalidate_config_cache(uint64_t ws)
{
    if (!r_is_objc_ptr(ws)) return;
    uint64_t cached = 0;
    remote_read(ws + 0x30, &cached, sizeof(cached));
    if (!r_is_objc_ptr(cached)) return;
    uint64_t zero = 0;
    remote_write(ws + 0x30, &zero, sizeof(zero));
    r_msg2(cached, "release", 0, 0, 0, 0);
    printf("[STAGEMGR] geometry: cached windowingConfiguration "
           "invalidated (was 0x%llx)\n", (unsigned long long)cached);
}

static void sm_apply_phone_geometry(uint64_t state, bool saveOriginals)
{
    uint64_t ws = sm_windowing_settings();
    if (!r_is_objc_ptr(ws)) {
        printf("[STAGEMGR] geometry: windowingSettings missing\n");
        return;
    }
    double bounds[4] = {0, 0, 390, 844};
    uint64_t screenCls = r_class("UIScreen");
    uint64_t screen = r_is_objc_ptr(screenCls)
        ? sm_call(screenCls, "mainScreen") : 0;
    if (r_is_objc_ptr(screen) && r_responds(screen, "bounds"))
        r_msg2_main_struct_ret(screen, "bounds", bounds, sizeof(bounds),
                               NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    double w = bounds[2] > 0 ? bounds[2] : 390;
    double h = bounds[3] > 0 ? bounds[3] : 844;
    double shortSide = w < h ? w : h;
    double longSide = w < h ? h : w;
    struct { const char *name; double value; } doubles[] = {
        // iPhone-tuned (390x844 measured, 2026-12-31): min window is
        // 168x260 in portrait -- clearly below the 180pt half tile so
        // two-up Split has a usable step, instead of the old 179x287
        // which sat 12pt under the tile and fought the grid.
        {"minimumWindowWidth", shortSide * 0.431},
        {"minimumWindowHeight", longSide * 0.308},
        // Corner 28 is 8.2% of a 343pt window (iPad: 2.8% of ~1000pt);
        // 20 keeps the same visual ratio class on Phone width.
        {"switcherCornerRadius", 20},
        {"threeDotsTopAffordanceLeadingEdgeOffset", 10},
        {"threeDotsTopAffordanceTopEdgeOffset", 8},
        {"windowControlsInlineLeadingEdgeOffset", 10},
        {"windowControlsInlineTopNoSafeAreaEdgeOffset", 8},
        {"windowControlsInlineTopWithSafeAreaEdgeOffset", 8},
        {"partiallyOffscreenWindowMargin", 16},
        {"slideOverEnterCenterRegionThreshold", 48},
        {"slideOverExitCenterRegionThreshold", 96},
        {"rimShadowOpacity", 0},
        {"rimShadowRadius", 0},
        {"diffuseShadowOpacity", 0},
        {"diffuseShadowRadius", 0},
        {"windowControlsModalLeadingEdgeOffset", 10},
        {"windowControlsModalTopNoSafeAreaEdgeOffset", 8},
        {"windowControlsModalTopWithSafeAreaEdgeOffset", 8},
        {NULL, 0},
    };
    for (int i = 0; doubles[i].name; i++) {
        char key[112];
        snprintf(key, sizeof(key), "geo:%s", doubles[i].name);
        double before = sm_double(ws, doubles[i].name);
        if (saveOriginals) sm_dict_set_double(state, key, before);
        sm_set_double(ws, doubles[i].name, doubles[i].value);
        printf("[STAGEMGR] geometry: %s %.1f -> %.1f (readback %.1f)\n",
               doubles[i].name, before, doubles[i].value,
               sm_double(ws, doubles[i].name));
    }
    if (saveOriginals)
        sm_dict_set_num(state, "geo:allowTrueMaximizeForAllApps",
                        sm_call(ws, "allowTrueMaximizeForAllApps"));
    if (r_responds(ws, "setAllowTrueMaximizeForAllApps:"))
        r_msg2_main(ws, "setAllowTrueMaximizeForAllApps:", 0, 0, 0, 0);
    // Resize/idiom follow (2026-12-30 17:15 JST: square outline,
    // app UI does not resize properly, Settings etc. not iPhone
    // size / fat). Rasterized scaling stretches the scene instead
    // of relayout; first-party apps must keep Phone idiom layout;
    // live resize must send animated scene size updates on the
    // grid so apps relayout during/after resize.
    struct { const char *name; uint64_t value; } bools[] = {
        {"fakeLaunchFirstPartyAppInPhoneIdiom", 1},
        {"rasterizeScaledApps", 0},
        {NULL, 0},
    };
    for (int i = 0; bools[i].name; i++) {
        char key[112], setter[128];
        snprintf(key, sizeof(key), "geo:%s", bools[i].name);
        snprintf(setter, sizeof(setter), "set%c%s:",
                 bools[i].name[0] - 'a' + 'A', bools[i].name + 1);
        if (saveOriginals)
            sm_dict_set_num(state, key, sm_call(ws, bools[i].name));
        if (r_responds(ws, setter))
            r_msg2_main(ws, setter, bools[i].value, 0, 0, 0);
        printf("[STAGEMGR] geometry: %s -> %llu (readback %llu)\n",
               bools[i].name, (unsigned long long)bools[i].value,
               (unsigned long long)sm_call(ws, bools[i].name));
    }
    uint64_t switcherSettings = sm_call(sm_call(sm_app(), "_switcherController"),
                                        "settings");
    struct { const char *name; uint64_t value; } sbools[] = {
        {"liveResizeUsesGrid", 1},
        {"liveResizeSendsAnimatedSceneSizeUpdates", 1},
        {NULL, 0},
    };
    for (int i = 0; sbools[i].name; i++) {
        char key[112], setter[128];
        snprintf(key, sizeof(key), "geo:%s", sbools[i].name);
        snprintf(setter, sizeof(setter), "set%c%s:",
                 sbools[i].name[0] - 'a' + 'A', sbools[i].name + 1);
        if (saveOriginals)
            sm_dict_set_num(state, key,
                            sm_call(switcherSettings, sbools[i].name));
        if (r_is_objc_ptr(switcherSettings) &&
            r_responds(switcherSettings, setter))
            r_msg2_main(switcherSettings, setter, sbools[i].value,
                        0, 0, 0);
        printf("[STAGEMGR] geometry: %s -> %llu (readback %llu)\n",
               sbools[i].name, (unsigned long long)sbools[i].value,
               (unsigned long long)sm_call(switcherSettings,
                                           sbools[i].name));
    }
    printf("[STAGEMGR] geometry verdict: bounds=%.0fx%.0f "
           "minWindow=%.0fx%.0f corner=%.1f maximize=%llu "
           "slideOverEnter=%.2f slideOverExit=%.2f\n",
           w, h, sm_double(ws, "minimumWindowWidth"),
           sm_double(ws, "minimumWindowHeight"),
           sm_double(ws, "switcherCornerRadius"),
           (unsigned long long)sm_call(ws, "allowTrueMaximizeForAllApps"),
           sm_double(ws, "slideOverEnterCenterRegionThreshold"),
           sm_double(ws, "slideOverExitCenterRegionThreshold"));
    // Frozen/black app on close+reopen (2026-12-30 17:07 JST):
    // discriminate scene flattening / resign-active settings in
    // the same log before changing their values.
    sm_invalidate_config_cache(ws);
    printf("[STAGEMGR] scene verdict: preventFlattening=%llu "
           "resignActivePartiallyOccluded=%llu rasterizeScaled=%llu\n",
           (unsigned long long)sm_call(ws,
               "preventFlatteningUnoccludedScenes"),
           (unsigned long long)sm_call(ws,
               "resignActivePartiallyOccludedWindows"),
           (unsigned long long)sm_call(ws, "rasterizeScaledApps"));
}

static void sm_restore_phone_geometry(uint64_t state)
{
    if (!r_is_objc_ptr(state)) return;
    uint64_t ws = sm_windowing_settings();
    if (!r_is_objc_ptr(ws)) return;
    const char *names[] = {"minimumWindowWidth", "minimumWindowHeight",
        "switcherCornerRadius", "threeDotsTopAffordanceLeadingEdgeOffset",
        "threeDotsTopAffordanceTopEdgeOffset",
        "windowControlsInlineLeadingEdgeOffset",
        "windowControlsInlineTopNoSafeAreaEdgeOffset",
        "windowControlsInlineTopWithSafeAreaEdgeOffset",
        "partiallyOffscreenWindowMargin",
        "slideOverEnterCenterRegionThreshold",
        "slideOverExitCenterRegionThreshold", "rimShadowOpacity",
        "rimShadowRadius", "diffuseShadowOpacity", "diffuseShadowRadius",
        "windowControlsModalLeadingEdgeOffset",
        "windowControlsModalTopNoSafeAreaEdgeOffset",
        "windowControlsModalTopWithSafeAreaEdgeOffset", NULL};
    for (int i = 0; names[i]; i++) {
        char key[112]; bool found = false;
        snprintf(key, sizeof(key), "geo:%s", names[i]);
        double v = sm_dict_get_double(state, key, &found);
        if (found) sm_set_double(ws, names[i], v);
    }
    bool found = false;
    uint64_t maximize = sm_dict_get_num(
        state, "geo:allowTrueMaximizeForAllApps", &found);
    if (found && r_responds(ws, "setAllowTrueMaximizeForAllApps:"))
        r_msg2_main(ws, "setAllowTrueMaximizeForAllApps:", maximize,
                    0, 0, 0);
    const char *boolNames[] = {"fakeLaunchFirstPartyAppInPhoneIdiom",
        "rasterizeScaledApps", NULL};
    for (int i = 0; boolNames[i]; i++) {
        char key[112], setter[128]; bool f = false;
        snprintf(key, sizeof(key), "geo:%s", boolNames[i]);
        snprintf(setter, sizeof(setter), "set%c%s:",
                 boolNames[i][0] - 'a' + 'A', boolNames[i] + 1);
        uint64_t v = sm_dict_get_num(state, key, &f);
        if (f && r_responds(ws, setter))
            r_msg2_main(ws, setter, v, 0, 0, 0);
    }
    uint64_t switcherSettings = sm_call(sm_call(sm_app(), "_switcherController"),
                                        "settings");
    const char *sboolNames[] = {"liveResizeUsesGrid",
        "liveResizeSendsAnimatedSceneSizeUpdates", NULL};
    for (int i = 0; sboolNames[i]; i++) {
        char key[112], setter[128]; bool f = false;
        snprintf(key, sizeof(key), "geo:%s", sboolNames[i]);
        snprintf(setter, sizeof(setter), "set%c%s:",
                 sboolNames[i][0] - 'a' + 'A', sboolNames[i] + 1);
        uint64_t v = sm_dict_get_num(state, key, &f);
        if (f && r_is_objc_ptr(switcherSettings) &&
            r_responds(switcherSettings, setter))
            r_msg2_main(switcherSettings, setter, v, 0, 0, 0);
    }
    sm_invalidate_config_cache(ws);
    printf("[STAGEMGR] geometry: originals restored\n");
}

// Rotation gate (user measurement 2026-12-30 16:44 JST: landscape
// does not rotate apps). -[SBFluidSwitcherViewController
// supportedInterfaceOrientations] IMP 0x224c3d638 is literally
// movz w0,#2; ret (portrait only) in 24A446. Borrow the donor
// -[SBFocusActivityPickerTransientOverlayViewController
// supportedInterfaceOrientations] IMP 0x2252c4338, literally
// movz w0,#26; ret (all but upside-down), save the original IMP
// and restore it on disable.
static uint64_t sm_orientation_method(void)
{
    uint64_t cls = r_class("SBFluidSwitcherViewController");
    uint64_t sel = r_sel("supportedInterfaceOrientations");
    if (!r_is_objc_ptr(cls) || !sel) return 0;
    return r_dlsym_call(R_TIMEOUT, "class_getInstanceMethod",
                        cls, sel, 0, 0, 0, 0, 0, 0);
}

static void sm_apply_orientation(uint64_t state, bool saveOriginals)
{
    uint64_t method = sm_orientation_method();
    uint64_t donorCls = r_class(
        "SBFocusActivityPickerTransientOverlayViewController");
    uint64_t sel = r_sel("supportedInterfaceOrientations");
    uint64_t donorMethod = r_is_objc_ptr(donorCls) && sel
        ? r_dlsym_call(R_TIMEOUT, "class_getInstanceMethod",
                       donorCls, sel, 0, 0, 0, 0, 0, 0) : 0;
    uint64_t donorImp = donorMethod
        ? r_dlsym_call(R_TIMEOUT, "method_getImplementation",
                       donorMethod, 0, 0, 0, 0, 0, 0, 0) : 0;
    uint64_t currentImp = method
        ? r_dlsym_call(R_TIMEOUT, "method_getImplementation",
                       method, 0, 0, 0, 0, 0, 0, 0) : 0;
    if (!method || !donorImp || !currentImp) {
        printf("[STAGEMGR] orientation: method/donor missing "
               "method=0x%llx donorImp=0x%llx\n",
               (unsigned long long)method,
               (unsigned long long)donorImp);
        return;
    }
    if (currentImp == donorImp) {
        printf("[STAGEMGR] orientation: already all-but-upside-down\n");
        return;
    }
    if (saveOriginals)
        sm_dict_set_num(state, "orientationImp", currentImp);
    uint64_t old = r_dlsym_call(R_TIMEOUT, "method_setImplementation",
                                method, donorImp, 0, 0, 0, 0, 0, 0);
    uint64_t fluid = sm_call(sm_call(sm_app(), "_switcherController"),
                             "switcherViewController");
    printf("[STAGEMGR] orientation verdict: mask=%llu oldImp=0x%llx "
           "donorImp=0x%llx\n",
           (unsigned long long)sm_call(fluid,
                                       "supportedInterfaceOrientations"),
           (unsigned long long)old, (unsigned long long)donorImp);
}

static void sm_restore_orientation(uint64_t state)
{
    if (!r_is_objc_ptr(state)) return;
    bool found = false;
    uint64_t imp = sm_dict_get_num(state, "orientationImp", &found);
    uint64_t method = sm_orientation_method();
    if (!found || !imp || !method) return;
    r_dlsym_call(R_TIMEOUT, "method_setImplementation",
                 method, imp, 0, 0, 0, 0, 0, 0);
    printf("[STAGEMGR] orientation: original IMP restored\n");
}

static uint64_t sm_switcher(void);
static bool sm_rect(uint64_t, const char *, double[4]);
static uint64_t sm_ivar_ptr(uint64_t, uint64_t);

// --- window controls (traffic lights) ---------------------------
// User 2026-12-30 17:23 JST: the three buttons at a window's
// top-left. 24A446 facts: preferredWindowControlsPlacement absent
// defaults to 1=Hidden (getter 0x22509482c); placement 2 is the
// inline form; the default modifier's
// topAffordanceOptionsMaskForLeafAppLayout: is literally
// mov x0,#0;ret (0x224a8acc4) while the floor modifier builds the
// stock nonzero mask (0x224acb2c4, base 0x63ff0). Stock-path form
// (overnight-mt-plan.md Patch B): placement getter <- return-2
// donor (SBDeckSwitcherModifier dockUpdateMode), then per overlay
// push the live floor-style mask + stock layout (style 2/3 only)
// through SBTopAffordanceViewController's own 5-arg
// updateTopAffordanceContextMenuWithOptions:... via
// r_msg2_main_raw5, so setElements:/hidden/layout all move
// together the way stock moves them. No mask poke, no forced
// layout, no SWK alpha/hidden forcing, never setHidden: on
// topVC (assertion failure in 24A446). Restore pushes
// options=0/hidden=YES (stock phone state) before unswapping.
// Originals saved in state, restored on disable.
static uint64_t sm_method(const char *cls, const char *sel)
{
    uint64_t c = r_class(cls), sl = r_sel(sel);
    if (!r_is_objc_ptr(c) || !sl) return 0;
    return r_dlsym_call(R_TIMEOUT, "class_getInstanceMethod",
                        c, sl, 0, 0, 0, 0, 0, 0);
}
static uint64_t sm_imp(uint64_t method)
{
    return method ? r_dlsym_call(R_TIMEOUT, "method_getImplementation",
                                 method, 0, 0, 0, 0, 0, 0, 0) : 0;
}
static bool sm_swap_imp(uint64_t state, const char *saveKey,
                        uint64_t method, uint64_t donorImp)
{
    uint64_t cur = sm_imp(method);
    if (!method || !donorImp || !cur) return false;
    if (cur == donorImp) return true;
    bool found = false;
    sm_dict_get_num(state, saveKey, &found);
    if (!found) sm_dict_set_num(state, saveKey, cur);
    r_dlsym_call(R_TIMEOUT, "method_setImplementation",
                 method, donorImp, 0, 0, 0, 0, 0, 0);
    return sm_imp(method) == donorImp;
}
static void sm_unswap_imp(uint64_t state, const char *saveKey,
                          uint64_t method)
{
    if (!r_is_objc_ptr(state) || !method) return;
    bool found = false;
    uint64_t imp = sm_dict_get_num(state, saveKey, &found);
    if (found && imp)
        r_dlsym_call(R_TIMEOUT, "method_setImplementation",
                     method, imp, 0, 0, 0, 0, 0, 0);
}
// class_getInstanceMethod returns the nearest superclass Method if
// the class does not define the selector itself; swapping that
// would rewrite the superclass for every subclass (the bug that
// once rewrote UIViewController). Return 0 unless the method is
// defined on cls.
static uint64_t sm_method_owned(const char *clsName, const char *selName)
{
    uint64_t cls = r_class(clsName);
    uint64_t sel = r_sel(selName);
    if (!r_is_objc_ptr(cls) || !sel) return 0;
    uint64_t method = r_dlsym_call(R_TIMEOUT, "class_getInstanceMethod",
                                   cls, sel, 0, 0, 0, 0, 0, 0);
    if (!method) return 0;
    uint64_t superCls = r_dlsym_call(R_TIMEOUT, "class_getSuperclass",
                                     cls, 0, 0, 0, 0, 0, 0, 0);
    if (r_is_objc_ptr(superCls)) {
        uint64_t superMethod =
            r_dlsym_call(R_TIMEOUT, "class_getInstanceMethod",
                         superCls, sel, 0, 0, 0, 0, 0, 0);
        if (superMethod && superMethod == method) {
            printf("[STAGEMGR] %s %s is inherited, not owned; "
                   "refusing swap\n", clsName, selName);
            return 0;
        }
    }
    return method;
}

#define SM_SIZING_SEL \
    "preferredSizingPolicyForSwitcherWindowManagementContext:" \
    "displayIdentity:contentOrientation:containerOrientation:"

// Force snap-to-grid (0) while Flexible is enabled: stock returns
// zoomed-to-fill (1, scaled "fat app") for apps that do not
// declare scene resizing, and maximized (2) for classic /
// non-flexible cases. Donor is
// -[SBDefaultImplementationsSwitcherModifier
// selectedActionTypeForLeafAppLayout:] @0x224a8acbc, verified
// byte-for-byte in the 24A446 DSC extract (analysis/bin/
// SpringBoard) on 2026-12-31: d2800000 d65f03c0 (mov x0,#0; ret),
// an 8-byte body ignoring self/arguments. Not the neighbouring
// topAffordanceOptionsMaskForLeafAppLayout: @0x224a8acc4 (also
// mov x0,#0;ret): that is a legacy swap target
// (controlsMaskImp), so a state dict from an older build could
// mean its current IMP is the floor modifier's, which reads its
// own ivars -- transplanting that onto SBApplication is the
// documented hazard. The selectedActionType donor is never a
// swap target anywhere in this tree. Class-wide for as long as
// enabled; restored in sm_restore (including
// rollback-on-failed-enable). Failure is partial, not fatal to
// Flexible: the verdict line says so.
static bool sm_apply_sizing_policy(uint64_t state)
{
    uint64_t method = sm_method_owned("SBApplication", SM_SIZING_SEL);
    uint64_t donor = sm_imp(sm_method_owned(
        "SBDefaultImplementationsSwitcherModifier",
        "selectedActionTypeForLeafAppLayout:"));
    uint64_t before = sm_imp(method);
    bool ok = method && donor && before &&
              sm_swap_imp(state, "sizingPolicyImp", method, donor);
    printf("[STAGEMGR] sizing verdict: swap=%d targetImp=0x%llx "
           "donorImp=0x%llx nowImp=0x%llx (expect now==donor, policy 0 "
           "snap-to-grid)\n", ok,
           (unsigned long long)before, (unsigned long long)donor,
           (unsigned long long)sm_imp(method));
    return ok;
}

static void sm_restore_sizing_policy(uint64_t state)
{
    sm_unswap_imp(state, "sizingPolicyImp",
                  sm_method_owned("SBApplication", SM_SIZING_SEL));
}

// SBWindowControlsLayout {style q, underlapsStatusBar B, margin
// CGPoint}. The local struct pads underlaps to 8 bytes; total
// must stay 32, which is what
// windowControlsLayoutForLiveContentOverlay: returns and what
// the 5-arg update's signature copies.
typedef struct {
    int64_t style;
    uint64_t underlaps;
    double margin[2];
} SMWindowControlsLayout;
_Static_assert(sizeof(SMWindowControlsLayout) == 32,
               "SBWindowControlsLayout must be 32 bytes");

static int64_t sm_interface_orientation(uint64_t fluid)
{
    uint64_t o = sm_call(fluid, "switcherInterfaceOrientation");
    if (o >= 1 && o <= 4) return (int64_t)o;
    uint64_t config = sm_call(fluid, "windowingConfiguration");
    o = sm_call(config, "interfaceOrientation");
    if (o >= 1 && o <= 4) return (int64_t)o;
    return 1;   // portrait; only reached if both live sources are absent
}

// One stock-path top-affordance update. Sizes are fixed by the
// 24A446 signature: options q, selectedActionType q, layout 32B,
// hidden B, interfaceOrientation q. Capture ok/sent immediately:
// the next r_msg_main* call overwrites both thread-local flags.
static bool sm_push_top_affordance(uint64_t receiver, uint64_t options,
                                   SMWindowControlsLayout layout,
                                   bool hidden, int64_t orientation,
                                   bool *sentOut)
{
    uint64_t selectedActionType = 0;
    unsigned char hid = hidden ? 1 : 0;
    r_msg2_main_raw5(receiver,
        "updateTopAffordanceContextMenuWithOptions:selectedActionType:"
        "layout:hidden:interfaceOrientation:",
        &options, sizeof(options),
        &selectedActionType, sizeof(selectedActionType),
        &layout, sizeof(layout),
        &hid, sizeof(hid),
        &orientation, sizeof(orientation));
    bool ok = r_last_main_ok();
    if (sentOut) *sentOut = r_last_main_sent();
    return ok;
}

typedef struct {
    int overlays, topPresent, nubCleared, pushed, preZeroed;
    int styleBad, noReceiver, shown, frameOk;
    uint64_t mask;          // mask pushed (show) -- same for all overlays
    int64_t orientation;
} SMControlsCounts;

// show=true: full floor-style mask, hidden=NO, stock layout
// (style 2/3 only; 0/1/4 means placement/flexible gating is
// wrong upstream and forcing a layout would fight stock --
// counted, logged, skipped).
// show=false (restore): options=0, hidden=YES, current layout
// preserved.
static SMControlsCounts sm_push_controls_all(bool show)
{
    SMControlsCounts c = {0};
    uint64_t fluid = sm_fluid();
    c.orientation = sm_interface_orientation(fluid);
    uint64_t context = sm_call(sm_switcher(), "windowManagementContext");
    bool autoStage =
        sm_call(context, "isAutomaticStageCreationEnabled") != 0;
    // Floor-modifier mask, embedded single display, flexible:
    // 0x5063ff2 (base 0x63ff0 | bit26 not-SlideOver | bit24
    // embedded | bit1 not-maximized) | bit25 (killing allowed --
    // stock includes it while flexible; omitting it plausibly
    // drops the close element) | bit3 iff automatic stage
    // creation. Maximized overlays swap bit1 for bit2 below.
    uint64_t maskBase = 0x5063ff2ULL | 0x2000000ULL |
                        (autoStage ? 0x8ULL : 0);
    c.mask = maskBase;

    uint64_t overlays = sm_call(fluid, "liveContentOverlays");
    uint64_t values = r_is_objc_ptr(overlays) &&
        r_responds(overlays, "allValues")
        ? r_msg2_main(overlays, "allValues", 0, 0, 0, 0) : 0;
    uint64_t n = r_is_objc_ptr(values) ? sm_call(values, "count") : 0;
    if (n > 6) n = 6;
    c.overlays = (int)n;

    for (uint64_t i = 0; i < n; i++) {
        uint64_t overlay = r_msg2_main(values, "objectAtIndex:",
                                       i, 0, 0, 0);
        uint64_t decorated = sm_call(overlay,
            "_medusaDecoratedDeviceApplicationSceneViewController");
        if (show && r_is_objc_ptr(decorated) &&
            r_responds(decorated, "setNubViewHidden:")) {
            r_msg2_main(decorated, "setNubViewHidden:", 0, 0, 0, 0);
            if (!sm_call(decorated, "isNubViewHidden")) c.nubCleared++;
        }
        uint64_t topVC = sm_ivar_ptr(decorated, 0x430);
        if (r_is_objc_ptr(topVC)) c.topPresent++;

        // Receiver: topVC if it answers, else the decorated VC,
        // whose implementation forwards verbatim to its topVC.
        const char *sel =
            "updateTopAffordanceContextMenuWithOptions:"
            "selectedActionType:layout:hidden:interfaceOrientation:";
        uint64_t receiver = 0;
        if (r_is_objc_ptr(topVC) && r_responds(topVC, sel))
            receiver = topVC;
        else if (r_is_objc_ptr(decorated) && r_responds(decorated, sel))
            receiver = decorated;
        if (!receiver) { c.noReceiver++; continue; }

        SMWindowControlsLayout layout = {4, 0, {0, 0}};  // Hidden
        bool haveLayout = false;
        if (show) {
            SMWindowControlsLayout stock = {0, 0, {0, 0}};
            if (r_is_objc_ptr(fluid) && r_responds(fluid,
                    "windowControlsLayoutForLiveContentOverlay:") &&
                r_msg2_main_struct_ret(fluid,
                    "windowControlsLayoutForLiveContentOverlay:",
                    &stock, sizeof(stock),
                    &overlay, sizeof(overlay),
                    NULL, 0, NULL, 0, NULL, 0) &&
                (stock.style == 2 || stock.style == 3)) {
                layout = stock;
                haveLayout = true;
            }
            if (!haveLayout) {
                printf("[STAGEMGR] controls: overlay %llu stock layout "
                       "style=%lld margin=%.1f,%.1f -- not forcing\n",
                       (unsigned long long)i, (long long)stock.style,
                       stock.margin[0], stock.margin[1]);
                c.styleBad++;
                continue;
            }
        } else if (r_is_objc_ptr(topVC)) {
            // Preserve whatever layout is live; restore only
            // zeroes the mask and hides. _windowControlsLayout
            // ivar at +0x448.
            haveLayout = remote_read(topVC + 0x448, &layout,
                                     sizeof(layout));
        }
        (void)haveLayout;   // hide with Hidden layout is still correct

        if (!show) {
            bool sent = false;
            if (sm_push_top_affordance(receiver, 0, layout, true,
                                       c.orientation, &sent))
                c.pushed++;
            continue;
        }

        uint64_t mask = maskBase;
        if (sm_call(overlay, "isMaximized"))
            mask = (mask & ~0x2ULL) | 0x4ULL;   // bit2 instead of bit1

        // setElements: runs only when options or orientation
        // changed. A mask poked by an older build can already
        // equal the target with stale elements, making a single
        // push a no-op; pre-zero only in exactly that case (or
        // when the readback failed).
        uint64_t curMask = 0;
        int64_t curOrient = 0;
        bool readOK = r_is_objc_ptr(topVC) &&
            remote_read(topVC + 0x3f8, &curMask, sizeof(curMask)) &&
            remote_read(topVC + 0x400, &curOrient, sizeof(curOrient));
        if (!readOK ||
            (curMask == mask && curOrient == c.orientation)) {
            bool sent = false;
            if (sm_push_top_affordance(receiver, 0, layout, true,
                                       c.orientation, &sent))
                c.preZeroed++;
            // Proceed to the full push regardless: it is the
            // next state, not a retry. If the pre-zero ran, the
            // full push is needed; if it did not, the full push
            // still sets hidden/layout.
        }
        bool sent = false;
        bool ok = sm_push_top_affordance(receiver, mask, layout, false,
                                         c.orientation, &sent);
        if (ok) c.pushed++;
        else printf("[STAGEMGR] controls: overlay %llu push failed "
                    "sent=%d (not retrying in-loop)\n",
                    (unsigned long long)i, sent);

        if (r_is_objc_ptr(topVC)) {
            if (r_responds(topVC, "setAutoHides:"))
                r_msg2_main(topVC, "setAutoHides:", 0, 0, 0, 0);
            // NOTE: -[SBTopAffordanceViewController setHidden:]
            // is an assertion failure in 24A446; never call it.
            // No SWK-view alpha/hidden forcing either: stock
            // alpha animation overwrites it on the next layout
            // update.
            unsigned char hid = 0xFF;
            uint64_t afterMask = 0;
            remote_read(topVC + 0x440, &hid, 1);
            remote_read(topVC + 0x3f8, &afterMask, sizeof(afterMask));
            if (hid == 0 && afterMask == mask) c.shown++;
            else printf("[STAGEMGR] controls: overlay %llu readback "
                        "mask=0x%llx want=0x%llx hidden=%u\n",
                        (unsigned long long)i,
                        (unsigned long long)afterMask,
                        (unsigned long long)mask, hid);
        }
        double f[4];
        if (sm_rect(sm_call(overlay, "windowControlsView"), "frame", f) &&
            f[2] > 0 && f[3] > 0) c.frameOk++;
    }
    return c;
}

// Per-app sizing sample via the scene-handle wrapper. Fail-soft;
// the wrapper may apply its own gating, so treat as
// discriminating evidence, not donor proof -- IMP equality in
// the sizing verdict is the proof of swap.
static int64_t sm_sizing_sample(void)
{
    uint64_t fluid = sm_fluid();
    uint64_t overlays = sm_call(fluid, "liveContentOverlays");
    uint64_t values = r_is_objc_ptr(overlays) &&
        r_responds(overlays, "allValues")
        ? r_msg2_main(overlays, "allValues", 0, 0, 0, 0) : 0;
    uint64_t overlay = r_is_objc_ptr(values) &&
        sm_call(values, "count") > 0
        ? r_msg2_main(values, "objectAtIndex:", 0, 0, 0, 0) : 0;
    uint64_t handle = sm_call(overlay, "sceneHandle");
    const char *sel =
        "_preferredSizingPolicyForContentOrientation:containerOrientation:";
    if (!r_is_objc_ptr(handle) || !r_responds(handle, sel)) return -1;
    int64_t o = sm_interface_orientation(fluid);
    return (int64_t)r_msg2_main(handle, sel, (uint64_t)o, (uint64_t)o,
                                0, 0);
}

static void sm_apply_controls(uint64_t state)
{
    bool placement = sm_swap_imp(state, "controlsPlacementImp",
        sm_method("SBDeviceApplicationSceneHandle",
                  "preferredWindowControlsPlacement"),
        sm_imp(sm_method("SBDeckSwitcherModifier", "dockUpdateMode")));
    SMControlsCounts c = sm_push_controls_all(true);
    printf("[STAGEMGR] controls verdict: placement2=%d overlays=%d "
           "nubCleared=%d topVC=%d pushed=%d preZeroed=%d styleBad=%d "
           "noReceiver=%d shown=%d frameNonzero=%d mask=0x%llx "
           "orientation=%lld (tap close/min/max; vphone-unverified)\n",
           placement, c.overlays, c.nubCleared, c.topPresent, c.pushed,
           c.preZeroed, c.styleBad, c.noReceiver, c.shown, c.frameOk,
           (unsigned long long)c.mask, (long long)c.orientation);
}

static void sm_restore_controls(uint64_t state)
{
    // Push stock state back while the placement swap is still
    // live (so the layout query still answers in the flexible
    // form), then unswap. Safe with no saved state:
    // options=0/hidden=YES is the stock phone state for these
    // objects. A failed push must not block restore: counts
    // only, unswaps proceed. setAutoHides:NO and nub state are
    // not restored (stock re-derives auto-hide from the
    // home-affordance path; default _autoHides is NO).
    SMControlsCounts c = sm_push_controls_all(false);
    printf("[STAGEMGR] controls restore: overlays=%d pushed=%d "
           "noReceiver=%d\n", c.overlays, c.pushed, c.noReceiver);
    sm_unswap_imp(state, "controlsPlacementImp",
        sm_method("SBDeviceApplicationSceneHandle",
                  "preferredWindowControlsPlacement"));
    sm_unswap_imp(state, "controlsMaskImp",
        sm_method("SBDefaultImplementationsSwitcherModifier",
                  "topAffordanceOptionsMaskForLeafAppLayout:"));
    sm_unswap_imp(state, "controlsSetHiddenImp",
        sm_method("SBTopAffordanceViewController", "setHidden:"));
    sm_unswap_imp(state, "controlsSetHiddenReasonImp",
        sm_method("SBTopAffordanceViewController",
                  "setHidden:forReason:animated:"));
    sm_unswap_imp(state, "controlsSetAutoHidesImp",
        sm_method("SBTopAffordanceViewController", "setAutoHides:"));
}


// iPhone-optimized windowing configuration (audit:
// sweep/audit-iphone17e-multitask-optimization.md). Settings alone
// do not resize existing/default windows: the configuration object
// carries iPad defaultWindowSize/grid/strip. Mutate the live
// configuration after regeneration to 17e usable bounds
// (390x844, notch top47/bottom34; landscape side47/bottom20).
// iPhone-tuned 2026-12-31 from measured screenshots: strip (48) and
// dock (72) are subtracted from usable bounds FIRST (the old values
// ignored both, so default 343 + strip 56 overflowed the 390 width
// and windows slid under the dock); side margin 12pt; default
// 366x676 portrait; grid 180/366/378 x 330/500/676; min 168x260;
// corner 20; edge/inter-item 6 so two 180 tiles + 6 gap + 12 margin
// = 378 exactly. Values are read back in the phone verdict log;
// stock-enforced minimums, if any, show up there.
static void sm_set_size(uint64_t obj, const char *name, double w, double h)
{
    char setter[128];
    snprintf(setter, sizeof(setter), "set%c%s:", name[0]-'a'+'A', name+1);
    if (!r_is_objc_ptr(obj) || !r_responds(obj, setter)) return;
    double v[2] = {w, h}; uint64_t ret = 0;
    r_msg2_main_struct_ret(obj, setter, &ret, sizeof(ret),
                           v, sizeof(v), NULL, 0, NULL, 0, NULL, 0);
}
static uint64_t sm_number_array(const double *vals, int n)
{
    uint64_t cls = r_class("NSMutableArray");
    uint64_t arr = r_is_objc_ptr(cls) ? sm_call(cls, "array") : 0;
    uint64_t numCls = r_class("NSNumber");
    if (!r_is_objc_ptr(arr) || !r_is_objc_ptr(numCls)) return 0;
    for (int i = 0; i < n; i++) {
        uint64_t v = 0;
        r_msg2_main_struct_ret(numCls, "numberWithDouble:", &v, sizeof(v),
                               &vals[i], sizeof(vals[i]),
                               NULL, 0, NULL, 0, NULL, 0);
        if (r_is_objc_ptr(v) && r_responds(arr, "addObject:"))
            r_msg2_main(arr, "addObject:", v, 0, 0, 0);
    }
    return arr;
}
// Square outline + stock relayout. Fundamental oversight found
// 2026-12-31 (user: latest build still broken): this block used to
// sit inside `if (!config)`, so in the normal case (configuration
// exists) the border clearing and the stock corner/relayout
// entries NEVER ran. It is now unconditional and runs after the
// configuration mutation below, on every enable.
static void sm_apply_outline_and_relayout(uint64_t fluid)
{
    uint64_t containers = sm_call(fluid, "visibleItemContainers");
    uint64_t cvals = r_is_objc_ptr(containers) &&
        r_responds(containers, "allValues")
        ? r_msg2_main(containers, "allValues", 0, 0, 0, 0) : 0;
    uint64_t cn = r_is_objc_ptr(cvals) ? sm_call(cvals, "count") : 0;
    if (cn > 8) cn = 8;
    int borderCleared = 0, rounded = 0;
    for (uint64_t i = 0; i < cn; i++) {
        uint64_t container = r_msg2_main(cvals, "objectAtIndex:",
                                         i, 0, 0, 0);
        if (!r_is_objc_ptr(container)) continue;
        double zeroBorder[5] = {0, 0, 0, 0, 0};
        if (r_responds(container, "setBorder:")) {
            r_msg2_main_raw(container, "setBorder:",
                            zeroBorder, sizeof(zeroBorder),
                            NULL, 0, NULL, 0, NULL, 0);
            borderCleared++;
        }
        sm_set_double(container, "shadowAlpha", 0);
        // 24A446: radii/border live on pageView subview layers via
        // setContentCornerRadii: / setBorder: (above), not container
        // layer. Config solarium/nonSolarium radii=20 set in
        // sm_apply_phone_configuration.
        if (r_responds(container, "setContentCornerRadii:")) {
            double radii[4] = {20, 20, 20, 20};
            r_msg2_main_raw(container, "setContentCornerRadii:",
                            radii, sizeof(radii), NULL, 0, NULL, 0, NULL, 0);
            rounded++;
        }
        if (r_responds(container, "setClipsToBounds:"))
            r_msg2_main(container, "setClipsToBounds:", 1, 0, 0, 0);
    }
    printf("[STAGEMGR] outline verdict: containers=%llu "
           "borderCleared=%d rounded=%d (vphone-unverified)\n",
           (unsigned long long)cn, borderCleared, rounded);
    if (r_responds(fluid, "_updateCornerRadiiiAndMaximizedState"))
        r_msg2_main(fluid, "_updateCornerRadiiiAndMaximizedState",
                    0, 0, 0, 0);
    if (r_responds(fluid, "_layoutVisibleItemsWithCompletion:"))
        r_msg2_main(fluid, "_layoutVisibleItemsWithCompletion:",
                    0, 0, 0, 0);
    if (r_responds(fluid, "_updateLayoutWithCompletion:"))
        r_msg2_main(fluid, "_updateLayoutWithCompletion:",
                    0, 0, 0, 0);
}

static void sm_apply_phone_configuration(void)
{
    uint64_t fluid = sm_fluid();
    uint64_t config = sm_call(fluid, "windowingConfiguration");
    if (!r_is_objc_ptr(config)) {
        sm_apply_outline_and_relayout(fluid);
        printf("[STAGEMGR] phone verdict: configuration missing\n");
        return;
    }
    double bounds[4] = {0,0,390,844};
    sm_rect(config, "containerBounds", bounds);
    double w = bounds[2] > 0 ? bounds[2] : 390;
    double h = bounds[3] > 0 ? bounds[3] : 844;
    bool portrait = h >= w;
    // Strip and dock come out of usable bounds first (see header).
    double stripW = 48, dockH = 72, edge = 6;
    double usableW = portrait ? w - 12 : w - 94;  // landscape notch sides
    double usableH = portrait ? h - 81 - dockH : h - 20;
    double defW = portrait ? usableW - 12 : usableW * 0.933;
    double defH = portrait ? usableH - 15 : usableH * 0.892;
    double minW = portrait ? 168 : 320;
    double minH = portrait ? 260 : 170;
    sm_set_size(config, "defaultWindowSize", defW, defH);
    sm_set_size(config, "minimumDefaultWindowSize", minW, minH);
    sm_set_size(config, "minimumResizablePhoneAppOnPadSize", minW, minH);
    // Phone apps may grow to the largest grid step, not just default.
    sm_set_size(config, "maximumResizablePhoneAppOnPadSize",
                usableW, portrait ? h - 81 - 16 : usableH - 24);
    sm_set_double(config, "maximumWindowHeightWithDock", usableH);
    double gw[3] = {portrait ? 180 : 360, portrait ? defW : 560,
                    usableW};
    double gh[3] = {portrait ? 330 : 170, portrait ? 500 : 260,
                    portrait ? defH : usableH - 24};
    uint64_t widths = sm_number_array(gw, 3);
    uint64_t heights = sm_number_array(gh, 3);
    if (r_is_objc_ptr(widths) && r_responds(config, "setGridWidths:"))
        r_msg2_main(config, "setGridWidths:", widths, 0, 0, 0);
    if (r_is_objc_ptr(heights) && r_responds(config, "setGridHeights:"))
        r_msg2_main(config, "setGridHeights:", heights, 0, 0, 0);
    struct { const char *n; double v; } vals[] = {
        {"stripWidth", stripW}, {"screenEdgePadding", edge},
        {"stageInterItemSpacing", edge},
        {"minimumOnscreenWindowMargin", 16},
        {"maximumWindowWidthForOverlapping", usableW},
        {"solariumStageCornerRadii", 20},
        {"nonSolariumStageCornerRadii", 20},
        {"stripCornerRadii", 12}, {"slideOverBorderWidth", 0},
        {"minimumWindowWidth", minW},
        {"minimumWindowHeight", minH}, {NULL, 0}};
    for (int i = 0; vals[i].n; i++) sm_set_double(config, vals[i].n, vals[i].v);
    double ds[2] = {-1,-1};
    if (r_responds(config, "defaultWindowSize"))
        r_msg2_main_struct_ret(config, "defaultWindowSize", ds, sizeof(ds),
                               NULL,0,NULL,0,NULL,0,NULL,0);
    printf("[STAGEMGR] phone verdict: bounds=%.0fx%.0f usable=%.0fx%.0f "
           "default=%.0fx%.0f gridW=%.0f/%.0f/%.0f gridH=%.0f/%.0f/%.0f "
           "strip=%.0f corner=%.0f slideBorder=%.0f\n",
           w, h, usableW, usableH, ds[0], ds[1], gw[0], gw[1], gw[2],
           gh[0], gh[1], gh[2], sm_double(config, "stripWidth"),
           sm_double(config, "solariumStageCornerRadii"),
           sm_double(config, "slideOverBorderWidth"));
    sm_apply_outline_and_relayout(fluid);
}

static void sm_diag_decoration(const char *when)
{
    uint64_t app = sm_app();
    uint64_t switcher = sm_call(app, "_switcherController");
    uint64_t context = sm_call(switcher, "windowManagementContext");
    uint64_t personality = sm_call(sm_fluid(), "personality");
    char personalityName[96];
    sm_class_name(personality, personalityName, sizeof(personalityName));
    uint64_t asd = sm_app_switcher_defaults();
    uint64_t settings = sm_call(switcher, "settings");
    uint64_t windowing = 0;
    if (!r_is_objc_ptr(settings)) {
        uint64_t defaultsCls = r_class("SBDefaults");
        uint64_t defaults = r_is_objc_ptr(defaultsCls)
            ? sm_call(defaultsCls, "localDefaults") : 0;
        if (r_is_objc_ptr(defaults))
            settings = sm_call(defaults, "appSwitcherSettings");
    }
    if (r_is_objc_ptr(settings))
        windowing = sm_call(settings, "windowingSettings");
    printf("[STAGEMGR] decoration %s: automaticStage=%llu restores=%llu "
           "personality=%s switcherCornerRadius=%.1f "
           "threeDotsOffset=%.1f,%.1f hideStrips=%llu hideDock=%llu "
           "hideStripsExt=%llu hideDockExt=%llu autoStageExt=%llu "
           "manualRestore=%llu bgNethermost=%llu manyForeground=%llu\n",
           when,
           (unsigned long long)sm_call(context, "isAutomaticStageCreationEnabled"),
           (unsigned long long)sm_call(context, "restoresPreviouslyOpenWindows"),
           personalityName[0] ? personalityName : "?",
           sm_double(windowing, "switcherCornerRadius"),
           sm_double(windowing, "threeDotsTopAffordanceLeadingEdgeOffset"),
           sm_double(windowing, "threeDotsTopAffordanceTopEdgeOffset"),
           (unsigned long long)sm_call(asd, "chamoisHideStrips"),
           (unsigned long long)sm_call(asd, "chamoisHideDock"),
           (unsigned long long)sm_call(asd, "chamoisHideStripsExternal"),
           (unsigned long long)sm_call(asd, "chamoisHideDockExternal"),
           (unsigned long long)sm_call(asd, "flexibleWindowingAutomaticStageCreationEnabledExternal"),
           (unsigned long long)sm_call(asd, "flexibleWindowingManualStageCreationShouldRestorePreviousOpenWindows"),
           (unsigned long long)sm_call(asd, "backgroundNethermostWindows"),
           (unsigned long long)sm_call(asd, "wantsManyForegroundWindows"));
}

static void sm_diag_gates(const char *when)
{
    uint64_t pc = sm_platform_controller();
    uint64_t app = sm_app();
    uint64_t switcher = sm_call(app, "_switcherController");
    uint64_t windowScene = sm_call(switcher, "windowScene");
    uint64_t context = sm_call(switcher, "windowManagementContext");
    uint64_t asd = sm_app_switcher_defaults();
    uint64_t dockCls = r_class("SBFloatingDockController");
    printf("[STAGEMGR] gates %s: G1 caps=%llu isMedusaCapable=%llu "
           "G2 supportsMultitasking=%llu "
           "G3 flexStorage=%u chamoisStorage=%u "
           "G4 medusaDefault=%llu chamoisDefault=%llu "
           "G5 baseStyle=%llu flexible=%llu isChamoisEnabled=%llu "
           "G6 floatingDockSupported=%llu floatingDockController=0x%llx "
           "G7 switcherIsMedusaCapable=%llu G8 slideOverStorage=%u\n", when,
           (unsigned long long)sm_call(pc, "medusaCapabilities"),
           (unsigned long long)sm_call(pc, "isMedusaCapable"),
           (unsigned long long)sm_call(windowScene, "supportsMultitasking"),
           sm_byte("___FlexibleWindowingUIStorage"),
           sm_byte("___ChamoisWindowingUIStorage"),
           (unsigned long long)sm_call(asd, "medusaMultitaskingEnabled"),
           (unsigned long long)sm_call(asd, "chamoisWindowingEnabled"),
           (unsigned long long)sm_call(context, "baseStyle"),
           (unsigned long long)sm_call(context, "isFlexibleWindowingEnabled"),
           (unsigned long long)sm_call(switcher, "isChamoisMultitaskingEnabled"),
           (unsigned long long)(r_is_objc_ptr(dockCls)
               ? sm_call(dockCls, "isFloatingDockSupported") : 0),
           (unsigned long long)sm_call(windowScene, "floatingDockController"),
           (unsigned long long)sm_call(switcher, "isMedusaCapable"),
           sm_byte("___SlideOverStorage"));
    sm_diag_decoration(when);
}


static void sm_context_values(uint64_t *, uint64_t *);
// --- resident foundation ----------------------------------------
// Fundamental oversight (2026-12-31, user: latest build still
// broken): controls/outline/configuration were mutated only on
// the instances that existed at enable time, while Cyanide itself
// was frontmost. Windows/containers created after the session
// detaches are stock objects and never saw those writes. The
// resident form is the same SpringBoard-autonomous frozen program
// themer/LiveWP use: NSInvocations on the fluid switcher, fired by
// an NSTimer (10 s, tolerance 5) and the undim notification, so
// stock corner/layout derivation re-runs for new windows without
// a pinned session or an app-side loop. Removed on restore.
static uint64_t sm_invocation(uint64_t target, const char *selName)
{
    if (!r_is_objc_ptr(target) || !r_responds(target, selName)) return 0;
    uint64_t sel = r_sel(selName);
    if (!sel) return 0;
    uint64_t sig = r_msg2_main(target, "methodSignatureForSelector:",
                               sel, 0, 0, 0);
    if (!r_is_objc_ptr(sig)) return 0;
    uint64_t cls = r_class("NSInvocation");
    uint64_t inv = r_is_objc_ptr(cls)
        ? r_msg2_main(cls, "invocationWithMethodSignature:", sig, 0, 0, 0)
        : 0;
    if (!r_is_objc_ptr(inv)) return 0;
    uint64_t retained = r_msg2_main(inv, "retain", 0, 0, 0, 0);
    if (r_is_objc_ptr(retained)) inv = retained;
    r_msg2_main(inv, "setTarget:", target, 0, 0, 0);
    r_msg2_main(inv, "setSelector:", sel, 0, 0, 0);
    r_msg2_main(inv, "retainArguments", 0, 0, 0, 0);
    return inv;
}

static void sm_remove_resident(uint64_t state)
{
    if (!r_is_objc_ptr(state)) return;
    bool found = false;
    uint64_t timer = sm_dict_get_num(state, "residentTimer", &found);
    if (found && timer && r_responds(timer, "invalidate"))
        r_msg2_main(timer, "invalidate", 0, 0, 0, 0);
    found = false;
    uint64_t programInv = sm_dict_get_num(state, "residentProgramInv",
                                          &found);
    if (found && programInv) {
        uint64_t centerCls = r_class("NSNotificationCenter");
        uint64_t center = r_is_objc_ptr(centerCls)
            ? sm_call(centerCls, "defaultCenter") : 0;
        if (r_is_objc_ptr(center) && r_responds(center, "removeObserver:"))
            r_msg2_main(center, "removeObserver:", programInv, 0, 0, 0);
    }
    sm_dict_set_num(state, "residentTimer", 0);
    sm_dict_set_num(state, "residentProgramInv", 0);
}

static void sm_install_resident(uint64_t state)
{
    sm_remove_resident(state);
    uint64_t fluid = sm_fluid();
    if (!r_is_objc_ptr(fluid)) {
        printf("[STAGEMGR] foundation verdict: resident=0 "
               "(fluid switcher missing)\n");
        return;
    }
    uint64_t arrCls = r_class("NSMutableArray");
    uint64_t program = r_is_objc_ptr(arrCls) ? sm_call(arrCls, "array") : 0;
    if (r_is_objc_ptr(program)) {
        uint64_t retained = r_msg2_main(program, "retain", 0, 0, 0, 0);
        if (r_is_objc_ptr(retained)) program = retained;
    }
    const char *sels[] = {"_updateCornerRadiiiAndMaximizedState",
                          "_layoutVisibleItemsWithCompletion:",
                          "_updateLayoutWithCompletion:", NULL};
    int targets = 0;
    for (int i = 0; sels[i] && r_is_objc_ptr(program); i++) {
        uint64_t inv = sm_invocation(fluid, sels[i]);
        if (!r_is_objc_ptr(inv)) continue;
        r_msg2_main(program, "addObject:", inv, 0, 0, 0);
        r_msg2(inv, "release", 0, 0, 0, 0);
        targets++;
    }
    uint64_t invokeSel = r_sel("invoke");
    uint64_t programInv = 0;
    if (r_is_objc_ptr(program) && targets > 0 && invokeSel &&
        r_responds(program, "makeObjectsPerformSelector:")) {
        uint64_t sig = r_msg2_main(program, "methodSignatureForSelector:",
            r_sel("makeObjectsPerformSelector:"), 0, 0, 0);
        uint64_t invCls = r_class("NSInvocation");
        programInv = r_is_objc_ptr(sig) && r_is_objc_ptr(invCls)
            ? r_msg2_main(invCls, "invocationWithMethodSignature:",
                          sig, 0, 0, 0) : 0;
        if (r_is_objc_ptr(programInv)) {
            uint64_t retained = r_msg2_main(programInv, "retain", 0, 0, 0, 0);
            if (r_is_objc_ptr(retained)) programInv = retained;
            r_msg2_main(programInv, "setTarget:", program, 0, 0, 0);
            r_msg2_main(programInv, "setSelector:",
                        r_sel("makeObjectsPerformSelector:"), 0, 0, 0);
            uint64_t argBuf = r_dlsym_call(R_TIMEOUT, "malloc", 8,
                                           0, 0, 0, 0, 0, 0, 0);
            if (argBuf) {
                remote_write64(argBuf, invokeSel);
                r_msg2_main(programInv, "setArgument:atIndex:",
                            argBuf, 2, 0, 0);
                r_free(argBuf);
            }
            r_msg2_main(programInv, "retainArguments", 0, 0, 0, 0);
        }
    }
    // No polling timer: settings-level fix, resident runs on undim only.
    bool timerOK = false, observerOK = false;
    uint64_t timer = 0;
    if (r_is_objc_ptr(programInv)) {
        uint64_t centerCls = r_class("NSNotificationCenter");
        uint64_t center = r_is_objc_ptr(centerCls)
            ? sm_call(centerCls, "defaultCenter") : 0;
        uint64_t name = r_nsstr_retained("SBLockScreenUndimmedNotification");
        if (r_is_objc_ptr(center) && invokeSel && r_is_objc_ptr(name) &&
            r_responds(center, "addObserver:selector:name:object:")) {
            r_msg2_main(center, "addObserver:selector:name:object:",
                        programInv, invokeSel, name, 0);
            observerOK = true;
        }
        if (r_is_objc_ptr(name)) r_msg2(name, "release", 0, 0, 0, 0);
    }
    sm_dict_set_num(state, "residentTimer", timer);
    sm_dict_set_num(state, "residentProgramInv", programInv);
    // Foundation verdict: one line that discriminates the whole
    // stack in a single measurement -- personality (must be the
    // windowing personality, not fluid), context, how many
    // overlays/containers existed at enable time (one-shot writes
    // only ever touched those), and resident installation.
    uint64_t personality = sm_call(sm_fluid(), "personality");
    char personalityName[96];
    sm_class_name(personality, personalityName, sizeof(personalityName));
    uint64_t baseStyle = 0, flexible = 0;
    sm_context_values(&baseStyle, &flexible);
    uint64_t overlays = sm_call(fluid, "liveContentOverlays");
    uint64_t containers = sm_call(fluid, "visibleItemContainers");
    printf("[STAGEMGR] foundation verdict: personality=%s "
           "baseStyle=%llu flexible=%llu overlaysAtEnable=%llu "
           "containersAtEnable=%llu residentTargets=%d timer=%d "
           "observer=%d (vphone-unverified)\n",
           personalityName[0] ? personalityName : "?",
           (unsigned long long)baseStyle,
           (unsigned long long)flexible,
           (unsigned long long)(r_is_objc_ptr(overlays)
               ? sm_call(overlays, "count") : 0),
           (unsigned long long)(r_is_objc_ptr(containers)
               ? sm_call(containers, "count") : 0),
           targets, timerOK, observerOK);
    if (r_is_objc_ptr(program)) r_msg2(program, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(programInv)) r_msg2(programInv, "release", 0, 0, 0, 0);
}

// --- staged enable / restore -------------------------------------
// Order is chosen so every intermediate state is SingleApp:
// enable writes defaults and the Flexible storage byte while caps
// is still 0 (supportsMultitasking false, so any observer-fired
// regeneration yields SingleApp), then caps, then at most one
// explicit regeneration. Restore drops caps first for the mirror
// reason. A defaults setter that already regenerated the context
// into the target state makes the explicit call a no-op skip,
// which the diag lines make visible.

static uint64_t sm_switcher(void)
{
    return sm_call(sm_app(), "_switcherController");
}

static void sm_context_values(uint64_t *baseStyle, uint64_t *flexible)
{
    uint64_t context = sm_call(sm_switcher(), "windowManagementContext");
    *baseStyle = sm_call(context, "baseStyle");
    *flexible = sm_call(context, "isFlexibleWindowingEnabled");
}


// Deep stage/decoration diag (bounded: at most 6 overlays, one-shot,
// no timers/observers). This is what discriminates the measured
// symptoms in one log:
//  controls missing: nubHidden / topVC nil / optionsMask=0 /
//    layoutStyle 0=Undefined,4=Hidden (placement missing maps to
//    Hidden) / controlsView frame zero, hidden or alpha 0
//  square corners: cornerRadii 0 with maximized=0 (visible-layout
//    miss) vs maximized=1 (stock) vs wantsEnhanced=0
//  overlap/mis-hit: overlay frames, stripWidth/prefers*, min window
//    size vs Phone bounds, floatingDockHeight (0 = dock missing
//    while settings prefer it shown)
// Ivar offsets are 24A446 class-dump verified:
//  SBMedusaDecorated...VC _topAffordanceViewController +0x430
//  SBTopAffordanceVC _optionsMask +0x3f8, _hidden +0x440,
//    _windowControlsLayout +0x448 {style, underlaps, margin}
static bool sm_rect(uint64_t obj, const char *sel, double out[4])
{
    out[0] = out[1] = out[2] = out[3] = -1;
    if (!r_is_objc_ptr(obj) || !r_responds(obj, sel)) return false;
    return r_msg2_main_struct_ret(obj, sel, out, sizeof(double) * 4,
                                  NULL, 0, NULL, 0, NULL, 0, NULL, 0);
}

static uint64_t sm_ivar_ptr(uint64_t obj, uint64_t offset)
{
    uint64_t value = 0;
    if (r_is_objc_ptr(obj)) remote_read(obj + offset, &value, sizeof(value));
    return r_is_objc_ptr(value) ? value : 0;
}

static void sm_diag_stage(const char *when)
{
    uint64_t switcher = sm_switcher();
    uint64_t fluid = sm_fluid();
    char fluidName[96];
    sm_class_name(fluid, fluidName, sizeof(fluidName));
    uint64_t config = sm_call(fluid, "windowingConfiguration");
    uint64_t layouts = sm_call(fluid, "appLayouts");
    uint64_t overlays = sm_call(fluid, "liveContentOverlays");
    uint64_t overlayCount = r_is_objc_ptr(overlays)
        ? sm_call(overlays, "count") : 0;
    printf("[STAGEMGR] stage %s: fluid=%s appLayouts=%llu overlays=%llu "
           "stripWidth=%.1f prefersStripHidden=%llu prefersDockHidden=%llu "
           "minWindow=%.0fx%.0f floatingDockHeight=%.1f\n", when,
           fluidName[0] ? fluidName : "?",
           (unsigned long long)(r_is_objc_ptr(layouts)
               ? sm_call(layouts, "count") : 0),
           (unsigned long long)overlayCount,
           sm_double(config, "stripWidth"),
           (unsigned long long)sm_call(config, "prefersStripHidden"),
           (unsigned long long)sm_call(config, "prefersDockHidden"),
           sm_double(config, "minimumWindowWidth"),
           sm_double(config, "minimumWindowHeight"),
           sm_double(fluid, "floatingDockHeight"));
    if (!r_is_objc_ptr(overlays) || !r_responds(overlays, "allValues"))
        return;
    uint64_t values = r_msg2_main(overlays, "allValues", 0, 0, 0, 0);
    if (!r_is_objc_ptr(values)) return;
    uint64_t n = sm_call(values, "count");
    if (n > 6) n = 6;
    for (uint64_t i = 0; i < n; i++) {
        uint64_t overlay = r_responds(values, "objectAtIndex:")
            ? r_msg2_main(values, "objectAtIndex:", i, 0, 0, 0) : 0;
        if (!r_is_objc_ptr(overlay)) continue;
        char overlayName[96];
        sm_class_name(overlay, overlayName, sizeof(overlayName));
        double radii[4];
        sm_rect(overlay, "cornerRadii", radii);
        uint64_t decorated = sm_call(overlay,
            "_medusaDecoratedDeviceApplicationSceneViewController");
        uint64_t topVC = sm_ivar_ptr(decorated, 0x430);
        uint64_t optionsMask = 0, layoutStyle = 0;
        unsigned char topHidden = 0xFF;
        double margin[2] = {-1, -1};
        if (r_is_objc_ptr(topVC)) {
            remote_read(topVC + 0x3f8, &optionsMask, sizeof(optionsMask));
            remote_read(topVC + 0x440, &topHidden, 1);
            remote_read(topVC + 0x448, &layoutStyle, sizeof(layoutStyle));
            remote_read(topVC + 0x458, margin, sizeof(margin));
        }
        uint64_t controls = sm_call(overlay, "windowControlsView");
        double cframe[4], oframe[4];
        sm_rect(controls, "frame", cframe);
        sm_rect(sm_call(overlay, "contentOverlayView"), "frame", oframe);
        printf("[STAGEMGR] decoration %s[%llu]: %s maximized=%llu "
               "cornerRadii=%.1f,%.1f,%.1f,%.1f wantsEnhanced=%llu "
               "layoutRole=%llu nubHidden=%llu topVC=0x%llx "
               "optionsMask=%llu topHidden=%u layoutStyle=%llu "
               "margin=%.1f,%.1f controls=0x%llx "
               "controlsFrame=%.0f,%.0f,%.0fx%.0f controlsHidden=%llu "
               "controlsAlpha=%.2f overlayFrame=%.0f,%.0f,%.0fx%.0f\n",
               when, (unsigned long long)i,
               overlayName[0] ? overlayName : "?",
               (unsigned long long)sm_call(overlay, "isMaximized"),
               radii[0], radii[1], radii[2], radii[3],
               (unsigned long long)sm_call(overlay,
                   "wantsEnhancedWindowingEnabled"),
               (unsigned long long)sm_call(decorated, "layoutRole"),
               (unsigned long long)sm_call(decorated, "isNubViewHidden"),
               (unsigned long long)topVC,
               (unsigned long long)optionsMask, topHidden,
               (unsigned long long)layoutStyle, margin[0], margin[1],
               (unsigned long long)controls,
               cframe[0], cframe[1], cframe[2], cframe[3],
               (unsigned long long)sm_call(controls, "isHidden"),
               sm_double(controls, "alpha"),
               oframe[0], oframe[1], oframe[2], oframe[3]);
    }
}

static uint64_t sm_default_get(uint64_t asd, const char *name)
{
    return sm_call(asd, name);
}

// Writes only when the value differs; returns whether it changed.
static bool sm_default_set(uint64_t asd, const char *name, uint64_t value)
{
    if (!r_is_objc_ptr(asd)) return false;
    uint64_t before = sm_default_get(asd, name);
    if ((before != 0) == (value != 0)) {
        printf("[STAGEMGR] stage: defaults %s already %llu, no write\n",
               name, (unsigned long long)before);
        return false;
    }
    char setter[128];
    snprintf(setter, sizeof(setter), "set%c%s:",
             name[0] - 'a' + 'A', name + 1);
    if (r_responds(asd, setter))
        r_msg2_main(asd, setter, value, 0, 0, 0);
    uint64_t after = sm_default_get(asd, name);
    printf("[STAGEMGR] stage: defaults %s %llu -> %llu\n", name,
           (unsigned long long)before, (unsigned long long)after);
    return true;
}

static bool sm_write_byte(const char *symbol, unsigned char value,
                          unsigned char *beforeOut)
{
    uint64_t addr = sm_symbol(symbol);
    unsigned char before = 0xFF, after = 0xFF;
    if (addr) remote_read(addr, &before, 1);
    if (beforeOut) *beforeOut = before;
    bool wrote = addr && before != value && remote_write(addr, &value, 1);
    if (addr) remote_read(addr, &after, 1);
    printf("[STAGEMGR] stage: %s addr=0x%llx %u -> %u (write=%d)\n",
           symbol, (unsigned long long)addr, before, after, wrote);
    return addr && after == value;
}

static bool sm_write_caps(uint64_t pc, uint64_t value)
{
    uint64_t before = sm_call(pc, "medusaCapabilities");
    bool wrote = before != value && remote_write64(pc + 0x28, value);
    uint64_t after = sm_call(pc, "medusaCapabilities");
    printf("[STAGEMGR] stage: caps %llu -> %llu (write=%d)\n",
           (unsigned long long)before, (unsigned long long)after, wrote);
    return after == value;
}


// --- no-reapply persistence bundle -------------------------------
// User question 2026-12-30 17:03 JST: can this persist without
// re-applying, e.g. via a WebClip bundled for SpringBoard
// autostart, or is this part plainly persistable? Real-binary
// answer: a WebClip is only an icon + URL; SpringBoard reads no
// bundled payload and runs nothing at startup for it, so a WebClip
// can only re-apply on tap. But this part IS plainly persistable:
// _SBFEffectiveDeviceClass() (SBF 0x1bb630854) consults
// +[FBSDeviceEmulationConfiguration isEmulatedDevice] /
// emulatedDeviceClass, whose defaults backing is the persistent
// domain com.apple.frontboardservices.device_emulation (keys
// FBSEnableDeviceEmulation / FBSEmulatedDeviceClass, verified in
// FrontBoardServices 24A446: _isEmulatedDeviceViaDefaults,
// FBSDeviceEmulationDefaults). With only those two keys set
// (no emulated bounds/artwork/home-button, so display geometry is
// untouched), a respring recomputes: EffectiveDeviceClass==2 ->
// caps init keeps medusaDeviceSimulation=4 as caps=2 instead of
// crushing it, Flexible storage default (os_feature &&
// Effective==2) is true, SlideOver default (Effective==2) is
// true, and medusaMultitaskingEnabled defaults on. That is the
// stock iPad decision chain, persisted in plists, no re-apply and
// no MobileGestalt/idiom rewrite. Geometry/orientation/dock are
// still in-memory and are re-applied by Enable; the bundle alone
// restores Flexible+Split/SlideOver availability after respring.
// Originals are saved in Cyanide's own defaults (survives the
// respring that loses the SpringBoard-side state) and restored
// on Disable, which also clears the bundle stock-off when no
// originals were saved (recovery after a frozen/black app: the
// 17:07 measurement; Disable is the recovery path and must work
// without any saved SpringBoard state).
static bool sm_pref_get_int(const char *domain, const char *key,
                            long long *valueOut)
{
    uint64_t k = r_cfstr(key), d = r_cfstr(domain);
    if (!k || !d) return false;
    r_dlsym_call(R_TIMEOUT, "CFPreferencesAppSynchronize", d,
                 0, 0, 0, 0, 0, 0, 0);
    uint64_t v = r_dlsym_call(R_TIMEOUT, "CFPreferencesCopyAppValue",
                              k, d, 0, 0, 0, 0, 0, 0);
    if (!r_last_call_ok() || !r_is_objc_ptr(v)) return false;
    if (valueOut)
        *valueOut = (long long)r_msg2_main(v, "longLongValue",
                                           0, 0, 0, 0);
    r_dlsym_call(R_TIMEOUT, "CFRelease", v, 0, 0, 0, 0, 0, 0, 0);
    return true;
}

static bool sm_pref_set_int(const char *domain, const char *key,
                            long long value, bool remove)
{
    uint64_t k = r_cfstr(key), d = r_cfstr(domain);
    uint64_t numCls = r_class("NSNumber");
    if (!k || !d || !r_is_objc_ptr(numCls)) return false;
    uint64_t v = remove ? 0
        : r_msg2_main(numCls, "numberWithLongLong:",
                      (uint64_t)value, 0, 0, 0);
    if (!remove && !r_is_objc_ptr(v)) return false;
    r_dlsym_call(R_TIMEOUT, "CFPreferencesSetAppValue", k, v, d,
                 0, 0, 0, 0, 0);
    r_dlsym_call(R_TIMEOUT, "CFPreferencesAppSynchronize", d,
                 0, 0, 0, 0, 0, 0, 0);
    long long readback = 0;
    bool present = sm_pref_get_int(domain, key, &readback);
    bool ok = remove ? !present : (present && readback == value);
    printf("[STAGEMGR] persist: %s/%s %s readback present=%d "
           "value=%lld ok=%d\n", domain, key,
           remove ? "removed" : "set", present, readback, ok);
    return ok;
}

static const struct { const char *domain; const char *key;
                      long long value; } sm_bundle[] = {
    {"com.apple.frontboardservices.device_emulation",
     "FBSEnableDeviceEmulation", 1},
    {"com.apple.frontboardservices.device_emulation",
     "FBSEmulatedDeviceClass", 2},
    {"com.apple.springboard", "SBMedusaDeviceSimulation", 4},
    {NULL, NULL, 0},
};

static NSString * const kSMBundleOriginals =
    @"StageManagerPersistentOriginals";

static bool sm_bundle_apply(void)
{
    NSUserDefaults *local = NSUserDefaults.standardUserDefaults;
    if (![local dictionaryForKey:kSMBundleOriginals]) {
        NSMutableDictionary *orig = [NSMutableDictionary dictionary];
        for (int i = 0; sm_bundle[i].domain; i++) {
            long long v = 0;
            bool present = sm_pref_get_int(sm_bundle[i].domain,
                                           sm_bundle[i].key, &v);
            [orig setObject:present
                    ? [NSNumber numberWithLongLong:v] : NSNull.null
                     forKey:[NSString stringWithUTF8String:
                                 sm_bundle[i].key]];
        }
        [local setObject:orig forKey:kSMBundleOriginals];
    }
    bool ok = true;
    for (int i = 0; sm_bundle[i].domain; i++)
        ok = sm_pref_set_int(sm_bundle[i].domain, sm_bundle[i].key,
                             sm_bundle[i].value, false) && ok;
    printf("[STAGEMGR] persist verdict: bundle %s "
           "(respring recomputes caps/storage/SlideOver stock)\n",
           ok ? "written" : "INCOMPLETE");
    return ok;
}

static bool sm_bundle_clear(void)
{
    NSUserDefaults *local = NSUserDefaults.standardUserDefaults;
    NSDictionary *orig = [local dictionaryForKey:kSMBundleOriginals];
    bool ok = true;
    for (int i = 0; sm_bundle[i].domain; i++) {
        id saved = [orig objectForKey:
            [NSString stringWithUTF8String:sm_bundle[i].key]];
        if ([saved isKindOfClass:[NSNumber class]])
            ok = sm_pref_set_int(sm_bundle[i].domain,
                                 sm_bundle[i].key,
                                 [saved longLongValue], false) && ok;
        else
            ok = sm_pref_set_int(sm_bundle[i].domain,
                                 sm_bundle[i].key, 0, true) && ok;
    }
    [local removeObjectForKey:kSMBundleOriginals];
    printf("[STAGEMGR] persist verdict: bundle %s "
           "(originals %s)\n", ok ? "cleared" : "INCOMPLETE",
           orig ? "restored" : "absent, stock-off removed");
    return ok;
}

// Regenerate only if the context is not already in the target
// state; the "about to" line is printed first so a hang during
// regeneration is identifiable from the log alone.
static void sm_regenerate_if_needed(bool wantFlexible, const char *why)
{
    uint64_t baseStyle = 0, flexible = 0;
    sm_context_values(&baseStyle, &flexible);
    bool isFlexible = baseStyle == 1 && flexible != 0;
    if (isFlexible == wantFlexible) {
        printf("[STAGEMGR] stage: context already %s "
               "(baseStyle=%llu flexible=%llu), regeneration skipped (%s)\n",
               wantFlexible ? "Flexible" : "SingleApp",
               (unsigned long long)baseStyle,
               (unsigned long long)flexible, why);
        return;
    }
    printf("[STAGEMGR] stage: about to regenerate context (%s), "
           "baseStyle=%llu flexible=%llu\n", why,
           (unsigned long long)baseStyle, (unsigned long long)flexible);
    sm_regenerate_context();
    sm_context_values(&baseStyle, &flexible);
    printf("[STAGEMGR] stage: after regeneration baseStyle=%llu "
           "flexible=%llu\n", (unsigned long long)baseStyle,
           (unsigned long long)flexible);
}

// Restore saved originals (state != 0) or stock-off values
// (state == 0: caps 0 per the deviceClass!=2 init crush, storage
// byte 0 = uninitialized so the next availability check recomputes
// the stock default, both defaults NO). The stock-off path makes
// Restore work even after a respring lost the saved state while
// the persisted defaults stayed on, and undoes the Chamois byte
// 4a22f6d forced. Returns true when the context is SingleApp.
static bool sm_restore(uint64_t app, uint64_t pc, uint64_t state)
{
    bool found = false;
    // FloatingDock we created for Stage Manager (G6) goes first, so
    // its own restore (stock Dock container, previous controller,
    // library pref, gate IMPs, additional-set removal) runs while
    // the context is still Flexible, as on a stock iPad turning
    // Stage Manager off. A dock the user enabled separately is not
    // owned and is left alone. No saved state (respring) means
    // ownership is unknown: do not stop a dock we cannot prove is
    // ours; its own toggle/session restore handles it, and the
    // verdict line says so.
    uint64_t dockOwned = r_is_objc_ptr(state)
        ? sm_dict_get_num(state, "dockOwned", &found) : 0;
    if (found && dockOwned) {
        bool dockStopped = floatingdock_has_state()
            ? floatingdock_stop_in_session() : true;
        printf("[STAGEMGR] stage: owned FloatingDock stop=%d\n",
               dockStopped);
        sm_dict_set_num(state, "dockOwned", 0);
    } else {
        printf("[STAGEMGR] stage: FloatingDock not owned by Stage "
               "Manager (savedState=%d hasState=%d), left as-is\n",
               r_is_objc_ptr(state) != 0, floatingdock_has_state());
    }
    sm_remove_resident(state);
    sm_bundle_clear();
    sm_restore_phone_geometry(state);
    sm_restore_orientation(state);
    sm_restore_controls(state);
    sm_restore_sizing_policy(state);
    found = false;
    uint64_t caps = r_is_objc_ptr(state)
        ? sm_dict_get_num(state, "caps", &found) : 0;
    if (!found) caps = 0;
    // 1. caps first: supportsMultitasking drops immediately.
    sm_write_caps(pc, caps);
    // 2. defaults (observer-fired regeneration now yields SingleApp).
    uint64_t asd = sm_app_switcher_defaults();
    const char *boolKeys[] = {"medusaMultitaskingEnabled",
                              "chamoisWindowingEnabled",
                              "chamoisHideStrips", "chamoisHideDock",
                              NULL};
    for (int i = 0; boolKeys[i]; i++) {
        char saveKey[112];
        snprintf(saveKey, sizeof(saveKey), "defaults:%s", boolKeys[i]);
        uint64_t saved = r_is_objc_ptr(state)
            ? sm_dict_get_num(state, saveKey, &found) : 0;
        sm_default_set(asd, boolKeys[i], found ? saved : 0);
    }
    // 3. storage bytes, exact saved byte (0 recomputes stock).
    const char *storages[] = {"___FlexibleWindowingUIStorage",
                              "___ChamoisWindowingUIStorage",
                              "___SlideOverStorage", NULL};
    const char *storageKeys[] = {"flexStorage", "chamoisStorage",
                                 "slideOverStorage", NULL};
    for (int i = 0; storages[i]; i++) {
        uint64_t saved = r_is_objc_ptr(state)
            ? sm_dict_get_num(state, storageKeys[i], &found) : 0;
        // A saved 255 is the old unreadable-address sentinel, not a
        // stock state; restoring it would write garbage. 0 means
        // recompute the stock default.
        sm_write_byte(storages[i],
                      (unsigned char)(found && saved <= 3 ? saved : 0),
                      NULL);
    }
    // 4. one regeneration if still Flexible.
    sm_regenerate_if_needed(false, "restore");
    uint64_t baseStyle = 0, flexible = 0;
    sm_context_values(&baseStyle, &flexible);
    bool restored = baseStyle == 0 && flexible == 0;
    printf("[STAGEMGR] verdict: restore %s baseStyle=%llu flexible=%llu "
           "savedState=%d\n", restored ? "ok" : "INCOMPLETE",
           (unsigned long long)baseStyle, (unsigned long long)flexible,
           r_is_objc_ptr(state) != 0);
    if (restored && r_is_objc_ptr(state))
        sm_assoc_set(app, "cyanideStageManagerState", 0);
    return restored;
}

bool stage_manager_enable_in_session(void)
{
    uint64_t app = sm_app();
    uint64_t pc = sm_platform_controller();
    if (!r_is_objc_ptr(app) || !r_is_objc_ptr(pc)) {
        log_user("[STAGEMGR] SBPlatformController missing; nothing changed.\n");
        return false;
    }
    uint64_t state = sm_assoc_get(app, "cyanideStageManagerState");
    bool already = r_is_objc_ptr(state);
    if (!already) {
        uint64_t dictCls = r_class("NSMutableDictionary");
        state = r_is_objc_ptr(dictCls)
            ? r_msg2_main(dictCls, "dictionary", 0, 0, 0, 0) : 0;
        if (r_is_objc_ptr(state)) {
            uint64_t retained = r_msg2_main(state, "retain", 0, 0, 0, 0);
            if (r_is_objc_ptr(retained)) state = retained;
            sm_assoc_set(app, "cyanideStageManagerState", state);
            r_msg2_main(state, "release", 0, 0, 0, 0);
        }
    }
    if (!r_is_objc_ptr(state)) {
        log_user("[STAGEMGR] Could not save originals; nothing changed.\n");
        return false;
    }
    sm_diag_context("before enable");
    sm_diag_gates("before enable");

    // Save originals before any write (kept across re-enables).
    uint64_t asd = sm_app_switcher_defaults();
    if (!already) {
        sm_dict_set_num(state, "caps", sm_call(pc, "medusaCapabilities"));
        sm_dict_set_num(state, "flexStorage",
                        sm_byte("___FlexibleWindowingUIStorage"));
        sm_dict_set_num(state, "chamoisStorage",
                        sm_byte("___ChamoisWindowingUIStorage"));
        sm_dict_set_num(state, "slideOverStorage",
                        sm_byte("___SlideOverStorage"));
        sm_dict_set_num(state, "defaults:medusaMultitaskingEnabled",
                        sm_default_get(asd, "medusaMultitaskingEnabled"));
        sm_dict_set_num(state, "defaults:chamoisWindowingEnabled",
                        sm_default_get(asd, "chamoisWindowingEnabled"));
        sm_dict_set_num(state, "defaults:chamoisHideStrips",
                        sm_default_get(asd, "chamoisHideStrips"));
        sm_dict_set_num(state, "defaults:chamoisHideDock",
                        sm_default_get(asd, "chamoisHideDock"));
        printf("[STAGEMGR] stage: originals saved\n");
    } else {
        printf("[STAGEMGR] stage: re-enable, keeping first originals\n");
    }

    // Modes are separate stock states (ActionKit MultitaskingMode /
    // SBAppSwitcherDefaults keys, 24A446): Full Screen =
    // medusa NO; Windowed Apps = medusa YES + chamois NO; Stage
    // Manager = medusa YES + chamois YES (automatic stage creation,
    // strip+dock). Split View / Slide Over are arrangements inside
    // Windowed/Stage (Slide Over has its own storage byte below).
    long long mode = [NSUserDefaults.standardUserDefaults
        integerForKey:@"StageManagerMode"]; // 1=Windowed 2=Stage
    if (mode != 2) mode = 1;
    bool modeChanged = false;
    {
        bool f = false;
        uint64_t prev = sm_dict_get_num(state, "mode", &f);
        modeChanged = f && (long long)prev != mode;
        sm_dict_set_num(state, "mode", (uint64_t)mode);
    }
    printf("[STAGEMGR] mode verdict: selected=%s changed=%d\n",
           mode == 2 ? "StageManager" : "WindowedApps", modeChanged);
    sm_default_set(asd, "medusaMultitaskingEnabled", 1);
    sm_default_set(asd, "chamoisWindowingEnabled", mode == 2 ? 1 : 0);
    // Strip and dock are the Split View / Slide Over entry points
    // inside Flexible; keep them visible.
    sm_default_set(asd, "chamoisHideStrips", 0);
    sm_default_set(asd, "chamoisHideDock", 0);
    sm_diag_context("after defaults stage");
    // Stage 2: Flexible storage byte only. The Chamois byte is a
    // stock feature-availability value (no device-class gate) and
    // is deliberately not written.
    printf("[STAGEMGR] stage: chamoisStorage=%u left untouched (stock)\n",
           sm_byte("___ChamoisWindowingUIStorage"));
    // 3 is the canonical true __SBFFeatureAvailabilityComputeBool
    // writes on a stock iPad (2=false, 0=uninitialized).
    bool ok = sm_write_byte("___FlexibleWindowingUIStorage", 3, NULL);
    // Slide Over stock gate: its feature byte defaults to
    // EffectiveDeviceClass==2 only, so on iPhone it stays false
    // and Slide Over cannot enter even inside Flexible. Write the
    // canonical true; Split View needs no byte (Flexible grid).
    bool slideOverOff = [NSUserDefaults.standardUserDefaults
        boolForKey:@"StageManagerSlideOverOff"];
    if (ok) ok = sm_write_byte("___SlideOverStorage",
                               slideOverOff ? 2 : 3, NULL);
    // Stage 3: caps last.
    if (ok) ok = sm_write_caps(pc, 2);
    // Stage 3.5: FloatingDock (G6), the stock Stage Manager dock.
    // Created before regeneration so windowing configuration sees
    // a real floatingDockHeight instead of preferring a dock that
    // does not exist (geometry/hit-test mismatch). Only when no
    // dock session exists; a separately enabled dock stays the
    // user's. Failure is partial, not silent and not fatal to
    // Flexible: verdict says dock=missing.
    bool dockOk = true;
    if (ok && !floatingdock_has_state()) {
        printf("[STAGEMGR] stage: about to create FloatingDock (G6)\n");
        dockOk = floatingdock_apply_in_session();
        sm_dict_set_num(state, "dockOwned", dockOk ? 1 : 0);
        printf("[STAGEMGR] stage: FloatingDock create=%d owned=%d\n",
               dockOk, dockOk);
    } else if (ok) {
        printf("[STAGEMGR] stage: FloatingDock already present, "
               "not owned by Stage Manager\n");
    }
    // Stage 3.6: Phone geometry + rotation mask, before the
    // context regenerates so configuration is built from them.
    if (ok) {
        sm_apply_phone_geometry(state, !already);
        sm_apply_orientation(state, !already);
        // Before regeneration, so app-layout attributes are
        // built with sizing policy 0. Partial on failure, not
        // folded into ok/rollback.
        sm_apply_sizing_policy(state);
        sm_apply_controls(state);
    }
    // Stage 4: at most one regeneration.
    // Always regenerate on enable: skipping when the context is
    // already Flexible (persistence bundle after respring, or a
    // previous session) can leave the fluid personality in place,
    // and every downstream query (mask/border/corner) then answers
    // from the wrong modifier chain.
    if (ok) {
        printf("[STAGEMGR] stage: regenerating context "
               "(modeChanged=%d, unconditional on enable)\n", modeChanged);
        sm_regenerate_context();
    }
    if (ok) {
        // Regeneration rebuilds configuration/affordances from iPad
        // defaults; reapply iPhone form on the live objects.
        sm_apply_phone_geometry(state, false);
        sm_apply_controls(state);
        // First point the wrapper sample is meaningful in a
        // Flexible context (expect 0 snap-to-grid).
        printf("[STAGEMGR] sizing sample: policy=%lld\n",
               (long long)sm_sizing_sample());
        sm_apply_phone_configuration();
        sm_install_resident(state);
    }

    uint64_t baseStyle = 0, flexible = 0;
    sm_context_values(&baseStyle, &flexible);
    sm_diag_gates("after enable");
    sm_diag_stage("after enable");
    if (!ok || baseStyle != 1 || flexible == 0) {
        printf("[STAGEMGR] verdict: enable FAILED (writes ok=%d "
               "baseStyle=%llu flexible=%llu); rolling back to "
               "originals\n", ok, (unsigned long long)baseStyle,
               (unsigned long long)flexible);
        bool restored = sm_restore(app, pc, state);
        log_user("[STAGEMGR] Stage Manager enable did not take; %s.\n",
                 restored ? "original state restored"
                          : "rollback incomplete, use Restore/respring");
        return false;
    }
    {
        uint64_t pipCls = r_class("SBPIPPegasusAdapter");
        uint64_t switcherSettings = sm_call(sm_switcher(),
                                            "switcherSettings");
        printf("[STAGEMGR] multitask verdict: split=half-width-grid "
               "slideOver=strip+dock pipAutoSupported=%llu "
               "centerWindowSizing=0x%llx stripHidden=%llu "
               "dockHidden=%llu\n",
               (unsigned long long)(r_is_objc_ptr(pipCls)
                   ? sm_call(pipCls, "_isAutoPictureInPictureSupported")
                   : 0),
               (unsigned long long)sm_call(switcherSettings,
                                           "centerWindowSizingSettings"),
               (unsigned long long)sm_default_get(asd, "chamoisHideStrips"),
               (unsigned long long)sm_default_get(asd, "chamoisHideDock"));
    }
    if ([NSUserDefaults.standardUserDefaults
            boolForKey:@"StageManagerPersistent"])
        sm_bundle_apply();
    printf("[STAGEMGR] verdict: enable %s baseStyle=%llu flexible=%llu "
           "dock=%s\n", dockOk ? "ok" : "PARTIAL",
           (unsigned long long)baseStyle, (unsigned long long)flexible,
           dockOk ? "present" : "MISSING (see [FLOATING-DOCK] lines)");
    log_user("[STAGEMGR] Stage Manager enabled in SpringBoard only; "
             "device class/idiom untouched. %s Disable to restore.\n",
             dockOk ? "FloatingDock created by the stock create path."
                    : "WARNING: FloatingDock missing, Stage Manager "
                      "is partial (no dock drag entry).");
    return true;
}

bool stage_manager_official_page_in_session(void)
{
    // Writes must happen in SpringBoard: Cyanide-process
    // CFPreferences writes land in the guest container and the
    // Settings gate never sees them (official page not rendering).
    long long mode = [NSUserDefaults.standardUserDefaults
        integerForKey:@"StageManagerMode"];
    if (mode != 2) mode = 1;
    bool ok = sm_bundle_apply();
    ok = sm_pref_set_int("com.apple.springboard",
                         "SBMedusaMultitaskingEnabled", 1, false) && ok;
    ok = sm_pref_set_int("com.apple.springboard",
                         "SBChamoisWindowingEnabled",
                         mode == 2 ? 1 : 0, false) && ok;
    printf("[STAGEMGR] official-page verdict: sbWrites=%d mode=%lld\n",
           ok, mode);
    return ok;
}

bool stage_manager_disable_in_session(void)
{
    uint64_t app = sm_app();
    uint64_t pc = sm_platform_controller();
    if (!r_is_objc_ptr(app) || !r_is_objc_ptr(pc)) {
        log_user("[STAGEMGR] SBPlatformController missing; "
                 "a respring also clears everything.\n");
        return false;
    }
    uint64_t state = sm_assoc_get(app, "cyanideStageManagerState");
    sm_diag_gates("before disable");
    sm_diag_stage("before disable");
    if (!r_is_objc_ptr(state))
        printf("[STAGEMGR] stage: no saved state; restoring "
               "stock-off values\n");
    bool restored = sm_restore(app, pc, state);
    sm_diag_gates("after disable");
    log_user("[STAGEMGR] Stage Manager %s.\n",
             restored ? "gates restored to originals"
                      : "restore incomplete; retry Restore or respring");
    return restored;
}
