//
//  stage_manager.m
//  Cyanide
//
//  See stage_manager.h. Gate map (24A446 IMP-verified):
//   1. SBPlatformController._medusaCapabilities (+0x28): 0=none,
//      1=pinned, 2=floating. isMedusaCapable == caps != 0;
//      SBWindowScene.supportsMultitasking derives from it.
//   2. ___FlexibleWindowingUIStorage / ___ChamoisWindowingUIStorage
//      bytes: 0=uninitialized, 2=false, otherwise true. Defaults are
//      os_feature_enabled(...) && EffectiveDeviceClass==2.
//   3. SBAppSwitcherDefaults medusaMultitaskingEnabled /
//      chamoisWindowingEnabled.
//   4. SBSwitcherController._generateWindowManagementContext picks
//      baseStyle 0=SingleApp / 1=Flexible; _handleMultitasking-
//      EnablementChange is the regeneration trigger.
//  FloatingDock's factory re-checks idiom/device class separately
//  and is NOT bypassed here; that missing piece is logged, not
//  silently substituted.
//  Stock form (2026-12-30 symptoms audit): a real iPad defaults
//  chamoisWindowingEnabled=NO; lighting Chamois AND Flexible took
//  a non-stock _generateWindowManagementContext branch and is the
//  prime suspect for heaviness, hard app opening and missing
//  window controls. Enable now lights Flexible only and forces
//  the Chamois storage/default to their stock off values
//  (originals saved, restored on disable).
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
           "threeDotsOffset=%.1f,%.1f hideStrips=%llu hideDock=%llu\n",
           when,
           (unsigned long long)sm_call(context, "isAutomaticStageCreationEnabled"),
           (unsigned long long)sm_call(context, "restoresPreviouslyOpenWindows"),
           personalityName[0] ? personalityName : "?",
           sm_double(windowing, "switcherCornerRadius"),
           sm_double(windowing, "threeDotsTopAffordanceLeadingEdgeOffset"),
           sm_double(windowing, "threeDotsTopAffordanceTopEdgeOffset"),
           (unsigned long long)sm_call(asd, "chamoisHideStrips"),
           (unsigned long long)sm_call(asd, "chamoisHideDock"));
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
           "G6 floatingDockSupported=%llu "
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
           (unsigned long long)sm_call(switcher, "isMedusaCapable"));
    sm_diag_decoration(when);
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
    sm_diag_context("before enable");
    sm_diag_gates("before enable");

    // 1. caps ivar (+0x28 in 24A446; verified by readback through
    //    -medusaCapabilities, rolled back if it does not take).
    uint64_t capsBefore = r_responds(pc, "medusaCapabilities")
        ? r_msg2_main(pc, "medusaCapabilities", 0, 0, 0, 0) : 0;
    if (!already) sm_dict_set_num(state, "caps", capsBefore);
    uint64_t capsAddr = pc + 0x28;
    uint64_t capsValue = 2; // floating
    bool capsWritten = remote_write64(capsAddr, capsValue);
    uint64_t capsAfter = r_responds(pc, "medusaCapabilities")
        ? r_msg2_main(pc, "medusaCapabilities", 0, 0, 0, 0) : 0;
    printf("[STAGEMGR] diag: caps %llu -> %llu (write=%d)\n",
           (unsigned long long)capsBefore, (unsigned long long)capsAfter,
           capsWritten);
    if (capsAfter != 2) {
        log_user("[STAGEMGR] medusaCapabilities did not take (now %llu); "
                 "rolling back.\n", (unsigned long long)capsAfter);
        remote_write64(capsAddr, capsBefore);
        return false;
    }

    // 2. Feature storage bytes: Flexible on, Chamois off (stock).
    const char *storages[] = {"___FlexibleWindowingUIStorage",
                              "___ChamoisWindowingUIStorage", NULL};
    const char *storageKeys[] = {"flexStorage", "chamoisStorage", NULL};
    const unsigned char storageValues[] = {1, 2};
    for (int i = 0; storages[i]; i++) {
        uint64_t addr = sm_symbol(storages[i]);
        unsigned char before = 0xFF, one = storageValues[i], after = 0xFF;
        if (addr) remote_read(addr, &before, 1);
        if (!already) sm_dict_set_num(state, storageKeys[i], before);
        bool wrote = addr && remote_write(addr, &one, 1);
        if (addr) remote_read(addr, &after, 1);
        printf("[STAGEMGR] diag: %s addr=0x%llx %u -> %u (write=%d)\n",
               storages[i], (unsigned long long)addr, before, after, wrote);
    }

    // 3. Defaults.
    uint64_t asd = sm_app_switcher_defaults();
    const char *boolKeys[] = {"medusaMultitaskingEnabled",
                              "chamoisWindowingEnabled", NULL};
    const uint64_t boolValues[] = {1, 0}; // stock: medusa on, chamois off
    for (int i = 0; boolKeys[i]; i++) {
        char getter[96], setter[112], saveKey[112];
        snprintf(getter, sizeof(getter), "%s", boolKeys[i]);
        snprintf(setter, sizeof(setter), "set%c%s:",
                 boolKeys[i][0] - 'a' + 'A', boolKeys[i] + 1);
        snprintf(saveKey, sizeof(saveKey), "defaults:%s", boolKeys[i]);
        uint64_t before = r_is_objc_ptr(asd) && r_responds(asd, getter)
            ? r_msg2_main(asd, getter, 0, 0, 0, 0) : 0;
        if (!already) sm_dict_set_num(state, saveKey, before);
        if (r_is_objc_ptr(asd) && r_responds(asd, setter))
            r_msg2_main(asd, setter, boolValues[i], 0, 0, 0);
        uint64_t after = r_is_objc_ptr(asd) && r_responds(asd, getter)
            ? r_msg2_main(asd, getter, 0, 0, 0, 0) : 0;
        printf("[STAGEMGR] diag: defaults %s %llu -> %llu\n",
               boolKeys[i], (unsigned long long)before,
               (unsigned long long)after);
    }

    // 4. Regenerate the window management context.
    sm_regenerate_context();
    sm_diag_context("after enable");
    sm_diag_gates("after enable");
    log_user("[STAGEMGR] Stage Manager gates enabled in SpringBoard "
             "only; device class/idiom untouched. FloatingDock's own "
             "factory gate is not bypassed. Disable to restore.\n");
    return true;
}

bool stage_manager_disable_in_session(void)
{
    uint64_t app = sm_app();
    uint64_t pc = sm_platform_controller();
    uint64_t state = r_is_objc_ptr(app)
        ? sm_assoc_get(app, "cyanideStageManagerState") : 0;
    if (!r_is_objc_ptr(state)) {
        log_user("[STAGEMGR] No saved state; nothing to restore "
                 "(a respring also clears everything).\n");
        return false;
    }
    bool found = false;
    uint64_t caps = sm_dict_get_num(state, "caps", &found);
    if (found && r_is_objc_ptr(pc)) {
        remote_write64(pc + 0x28, caps);
        printf("[STAGEMGR] diag: caps restored to %llu\n",
               (unsigned long long)caps);
    }
    const char *storages[] = {"___FlexibleWindowingUIStorage",
                              "___ChamoisWindowingUIStorage", NULL};
    const char *storageKeys[] = {"flexStorage", "chamoisStorage", NULL};
    for (int i = 0; storages[i]; i++) {
        uint64_t saved = sm_dict_get_num(state, storageKeys[i], &found);
        uint64_t addr = sm_symbol(storages[i]);
        if (!found || !addr) continue;
        // 0 meant uninitialized; 2 (false) is the restore equivalent.
        unsigned char byte = saved == 0 ? 2 : (unsigned char)saved;
        remote_write(addr, &byte, 1);
        printf("[STAGEMGR] diag: %s restored byte=%u\n", storages[i], byte);
    }
    uint64_t asd = sm_app_switcher_defaults();
    const char *boolKeys[] = {"medusaMultitaskingEnabled",
                              "chamoisWindowingEnabled", NULL};
    for (int i = 0; boolKeys[i]; i++) {
        char setter[112], saveKey[112];
        snprintf(setter, sizeof(setter), "set%c%s:",
                 boolKeys[i][0] - 'a' + 'A', boolKeys[i] + 1);
        snprintf(saveKey, sizeof(saveKey), "defaults:%s", boolKeys[i]);
        uint64_t saved = sm_dict_get_num(state, saveKey, &found);
        if (found && r_is_objc_ptr(asd) && r_responds(asd, setter))
            r_msg2_main(asd, setter, saved, 0, 0, 0);
    }
    sm_regenerate_context();
    sm_diag_context("after disable");
    sm_diag_gates("after disable");
    sm_assoc_set(app, "cyanideStageManagerState", 0);
    log_user("[STAGEMGR] Stage Manager gates restored to originals.\n");
    return true;
}
