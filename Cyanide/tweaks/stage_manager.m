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
//  FloatingDock's factory re-checks idiom/device class separately
//  and is NOT bypassed here; that missing piece is logged, not
//  silently substituted.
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
#import "remote_objc.h"
#import "../LogTextView.h"
#import "../TaskRop/RemoteCall.h"

#import <stdio.h>
#import <string.h>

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

static uint64_t sm_symbol(const char *name)
{
    uint64_t namePtr = r_alloc_str(name);
    if (!namePtr) return 0;
    uint64_t sym = r_dlsym_call(R_TIMEOUT, "dlsym", (uint64_t)-2,
                                namePtr, 0, 0, 0, 0, 0, 0);
    r_free(namePtr);
    return sym;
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

static void sm_diag_decoration(const char *when)
{
    uint64_t app = sm_app();
    uint64_t switcher = sm_call(app, "_switcherController");
    uint64_t context = sm_call(switcher, "windowManagementContext");
    uint64_t personality = sm_call(switcher, "personality");
    char personalityName[96];
    sm_class_name(personality, personalityName, sizeof(personalityName));
    uint64_t asd = sm_app_switcher_defaults();
    uint64_t settings = sm_call(switcher, "switcherSettings");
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
           "G7 switcherIsMedusaCapable=%llu\n", when,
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
           (unsigned long long)sm_call(switcher, "isMedusaCapable"));
    sm_diag_decoration(when);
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
    uint64_t caps = r_is_objc_ptr(state)
        ? sm_dict_get_num(state, "caps", &found) : 0;
    if (!found) caps = 0;
    // 1. caps first: supportsMultitasking drops immediately.
    sm_write_caps(pc, caps);
    // 2. defaults (observer-fired regeneration now yields SingleApp).
    uint64_t asd = sm_app_switcher_defaults();
    const char *boolKeys[] = {"medusaMultitaskingEnabled",
                              "chamoisWindowingEnabled", NULL};
    for (int i = 0; boolKeys[i]; i++) {
        char saveKey[112];
        snprintf(saveKey, sizeof(saveKey), "defaults:%s", boolKeys[i]);
        uint64_t saved = r_is_objc_ptr(state)
            ? sm_dict_get_num(state, saveKey, &found) : 0;
        sm_default_set(asd, boolKeys[i], found ? saved : 0);
    }
    // 3. storage bytes, exact saved byte (0 recomputes stock).
    const char *storages[] = {"___FlexibleWindowingUIStorage",
                              "___ChamoisWindowingUIStorage", NULL};
    const char *storageKeys[] = {"flexStorage", "chamoisStorage", NULL};
    for (int i = 0; storages[i]; i++) {
        uint64_t saved = r_is_objc_ptr(state)
            ? sm_dict_get_num(state, storageKeys[i], &found) : 0;
        sm_write_byte(storages[i],
                      (unsigned char)(found ? saved : 0), NULL);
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
        sm_dict_set_num(state, "defaults:medusaMultitaskingEnabled",
                        sm_default_get(asd, "medusaMultitaskingEnabled"));
        sm_dict_set_num(state, "defaults:chamoisWindowingEnabled",
                        sm_default_get(asd, "chamoisWindowingEnabled"));
        printf("[STAGEMGR] stage: originals saved\n");
    } else {
        printf("[STAGEMGR] stage: re-enable, keeping first originals\n");
    }

    // Stage 1: defaults while caps is still off. Stock iPad values:
    // medusa YES, chamois NO.
    sm_default_set(asd, "medusaMultitaskingEnabled", 1);
    sm_default_set(asd, "chamoisWindowingEnabled", 0);
    sm_diag_context("after defaults stage");
    // Stage 2: Flexible storage byte only. The Chamois byte is a
    // stock feature-availability value (no device-class gate) and
    // is deliberately not written.
    printf("[STAGEMGR] stage: chamoisStorage=%u left untouched (stock)\n",
           sm_byte("___ChamoisWindowingUIStorage"));
    // 3 is the canonical true __SBFFeatureAvailabilityComputeBool
    // writes on a stock iPad (2=false, 0=uninitialized).
    bool ok = sm_write_byte("___FlexibleWindowingUIStorage", 3, NULL);
    // Stage 3: caps last.
    if (ok) ok = sm_write_caps(pc, 2);
    // Stage 4: at most one regeneration.
    if (ok) sm_regenerate_if_needed(true, "enable");

    uint64_t baseStyle = 0, flexible = 0;
    sm_context_values(&baseStyle, &flexible);
    sm_diag_gates("after enable");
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
    printf("[STAGEMGR] verdict: enable ok baseStyle=%llu flexible=%llu\n",
           (unsigned long long)baseStyle, (unsigned long long)flexible);
    log_user("[STAGEMGR] Stage Manager gates enabled in SpringBoard "
             "only; device class/idiom untouched. FloatingDock's own "
             "factory gate is not bypassed. Disable to restore.\n");
    return true;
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
