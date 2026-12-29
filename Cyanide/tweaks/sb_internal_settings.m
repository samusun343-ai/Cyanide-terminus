//
//  sb_internal_settings.m
//  Cyanide
//
//  See sb_internal_settings.h. Facts from the iOS 27.0.1 (24A446) binaries
//  extracted from the IPSW dyld cache:
//   - SpringBoard contains SBPrototypeController (+sharedInstance,
//     -rootSettings, PTUIClient) and SBRootSettings (PTSettings subclass).
//     The classic -showOrHide is gone; presentation normally goes through a
//     PrototypeToolsUI XPC server (PTUIServer showPrototypingUI etc.).
//   - PrototypeToolsUI.framework is LC_LOAD_DYLIB-linked into SpringBoard and
//     contains PTUISettingsController (-initWithRootSettings:,
//     -initWithRootModule:, _canShowWhileLocked) — the settings table UI.
//   - SpringBoard contains dozens of PTDomain subclasses (SBAppSwitcherDomain,
//     SBHomeGestureDomain, ...) each with +rootSettings / +rootSettingsClass.
//  So the UI can be built in-process: PTUISettingsController with the root
//  settings object, in our own overlay UIWindow at a high window level.
//  The window/controller are retained by a state dictionary associated with
//  UIApplication, so hide works from a later session. Dismissing via the
//  controller's own dismiss button leaves the (hidden) window in place;
//  hide removes it. A respring discards everything.
//

#import "sb_internal_settings.h"
#import "remote_objc.h"
#import "../LogTextView.h"
#import "../TaskRop/RemoteCall.h"

#import <stdio.h>
#import <string.h>

static uint64_t sbis_assoc_get(uint64_t owner, const char *keyName)
{
    uint64_t key = r_sel(keyName);
    if (!r_is_objc_ptr(owner) || !key) return 0;
    uint64_t value = r_dlsym_call(R_TIMEOUT, "objc_getAssociatedObject",
                                  owner, key, 0, 0, 0, 0, 0, 0);
    return r_is_objc_ptr(value) ? value : 0;
}

static void sbis_assoc_set(uint64_t owner, const char *keyName, uint64_t value)
{
    uint64_t key = r_sel(keyName);
    if (!r_is_objc_ptr(owner) || !key) return;
    r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject",
                 owner, key, value, 1 /* RETAIN_NONATOMIC */, 0, 0, 0, 0);
}

static uint64_t sbis_app(void)
{
    uint64_t cls = r_class("UIApplication");
    if (!r_is_objc_ptr(cls)) return 0;
    uint64_t app = r_msg2_main(cls, "sharedApplication", 0, 0, 0, 0);
    return r_is_objc_ptr(app) ? app : 0;
}

static uint64_t sbis_dict_get(uint64_t dict, const char *keyName)
{
    if (!r_is_objc_ptr(dict)) return 0;
    uint64_t key = r_nsstr_retained(keyName);
    if (!r_is_objc_ptr(key)) return 0;
    uint64_t value = r_msg2_main(dict, "objectForKey:", key, 0, 0, 0);
    r_msg2(key, "release", 0, 0, 0, 0);
    return r_is_objc_ptr(value) ? value : 0;
}

static void sbis_dict_set(uint64_t dict, const char *keyName, uint64_t value)
{
    if (!r_is_objc_ptr(dict)) return;
    uint64_t key = r_nsstr_retained(keyName);
    if (!r_is_objc_ptr(key)) return;
    if (r_is_objc_ptr(value)) {
        r_msg2_main(dict, "setObject:forKey:", value, key, 0, 0);
    } else {
        r_msg2_main(dict, "removeObjectForKey:", key, 0, 0, 0);
    }
    r_msg2(key, "release", 0, 0, 0, 0);
}

bool sb_internal_settings_hide_in_session(void)
{
    uint64_t app = sbis_app();
    if (!app) return false;
    uint64_t state = sbis_assoc_get(app, "cyanideSBInternalSettingsState");
    if (!state) {
        printf("[SBINTERNAL] hide: no state (not shown)\n");
        return true;
    }
    uint64_t window = sbis_dict_get(state, "window");
    if (r_is_objc_ptr(window)) {
        r_msg2_main(window, "setHidden:", 1, 0, 0, 0);
        r_msg2_main(window, "setRootViewController:", 0, 0, 0, 0);
    }
    sbis_assoc_set(app, "cyanideSBInternalSettingsState", 0);
    log_user("[SBINTERNAL] Internal settings hidden.\n");
    return true;
}

void sb_internal_settings_forget_remote_state(void)
{
    // State lives in SpringBoard; nothing app-side to forget.
}

bool sb_internal_settings_show_in_session(const char *domainClassName)
{
    uint64_t app = sbis_app();
    if (!app) {
        log_user("[SBINTERNAL] UIApplication missing; nothing changed.\n");
        return false;
    }
    sb_internal_settings_hide_in_session();

    // Resolve the root settings object.
    uint64_t rootSettings = 0;
    const char *source = "SBPrototypeController.rootSettings";
    if (domainClassName && domainClassName[0]) {
        uint64_t domainCls = r_class(domainClassName);
        if (r_is_objc_ptr(domainCls) && r_responds(domainCls, "rootSettings")) {
            rootSettings = r_msg2_main(domainCls, "rootSettings", 0, 0, 0, 0);
            source = domainClassName;
        }
        if (!r_is_objc_ptr(rootSettings)) {
            printf("[SBINTERNAL] diag: domain %s rootSettings missing, "
                   "falling back to SBPrototypeController\n", domainClassName);
            rootSettings = 0;
        }
    }
    if (!r_is_objc_ptr(rootSettings)) {
        uint64_t controllerCls = r_class("SBPrototypeController");
        uint64_t controller = r_is_objc_ptr(controllerCls)
            ? r_msg(controllerCls, r_sel("sharedInstance"), 0, 0, 0, 0) : 0;
        if (!r_is_objc_ptr(controller) && r_is_objc_ptr(controllerCls)) {
            controller = r_msg2_main(controllerCls, "sharedInstance", 0, 0, 0, 0);
        }
        if (r_is_objc_ptr(controller) && r_responds(controller, "rootSettings")) {
            rootSettings = r_msg2_main(controller, "rootSettings", 0, 0, 0, 0);
        }
        printf("[SBINTERNAL] diag: SBPrototypeController=0x%llx rootSettings=0x%llx\n",
               (unsigned long long)controller, (unsigned long long)rootSettings);
    }
    if (!r_is_objc_ptr(rootSettings)) {
        log_user("[SBINTERNAL] No root settings object found; nothing changed.\n");
        return false;
    }

    // PTUISettingsController (PrototypeToolsUI, linked into SpringBoard).
    uint64_t settingsCls = r_class("PTUISettingsController");
    if (!r_is_objc_ptr(settingsCls)) {
        // Try loading the framework explicitly, then look again.
        uint64_t path = r_alloc_str(
            "/System/Library/PrivateFrameworks/PrototypeToolsUI.framework/PrototypeToolsUI");
        if (path) {
            r_dlsym_call(R_TIMEOUT, "dlopen", path, 2, 0, 0, 0, 0, 0, 0);
            r_free(path);
        }
        settingsCls = r_class("PTUISettingsController");
    }
    if (!r_is_objc_ptr(settingsCls) ||
        !r_responds(settingsCls, "alloc")) {
        log_user("[SBINTERNAL] PTUISettingsController missing; nothing changed.\n");
        return false;
    }
    uint64_t settingsVC = r_msg2_main(settingsCls, "alloc", 0, 0, 0, 0);
    settingsVC = r_is_objc_ptr(settingsVC)
        ? r_msg2_main(settingsVC, "initWithRootSettings:", rootSettings, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(settingsVC)) {
        log_user("[SBINTERNAL] PTUISettingsController init failed; nothing changed.\n");
        return false;
    }
    printf("[SBINTERNAL] diag: PTUISettingsController=0x%llx source=%s\n",
           (unsigned long long)settingsVC, source);

    // Overlay window on the main screen, above apps and the lock screen UI
    // (PTUISettingsController answers _canShowWhileLocked).
    uint64_t screenCls = r_class("UIScreen");
    uint64_t screen = r_is_objc_ptr(screenCls)
        ? r_msg2_main(screenCls, "mainScreen", 0, 0, 0, 0) : 0;
    struct { double x, y, w, h; } bounds = {0, 0, 390, 844};
    if (r_is_objc_ptr(screen)) {
        r_msg2_main_struct_ret(screen, "bounds", &bounds, sizeof(bounds),
                               NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    }
    uint64_t windowCls = r_class("UIWindow");
    uint64_t window = r_is_objc_ptr(windowCls)
        ? r_msg2_main(windowCls, "alloc", 0, 0, 0, 0) : 0;
    window = r_is_objc_ptr(window)
        ? r_msg2_main_raw(window, "initWithFrame:", &bounds, sizeof(bounds),
                          NULL, 0, NULL, 0, NULL, 0)
        : 0;
    if (!r_is_objc_ptr(window)) {
        r_msg2_main(settingsVC, "release", 0, 0, 0, 0);
        log_user("[SBINTERNAL] Could not create overlay window; nothing changed.\n");
        return false;
    }
    // Attach to the key window's scene when available so the window is in
    // the active scene hierarchy.
    uint64_t keyWindow = r_msg2_main(app, "keyWindow", 0, 0, 0, 0);
    if (r_is_objc_ptr(keyWindow) && r_responds(keyWindow, "windowScene")) {
        uint64_t scene = r_msg2_main(keyWindow, "windowScene", 0, 0, 0, 0);
        if (r_is_objc_ptr(scene) && r_responds(window, "setWindowScene:")) {
            r_msg2_main(window, "setWindowScene:", scene, 0, 0, 0);
        }
    }
    double level = 2000.0; // above alert/status; below nothing user-facing
    r_msg2_main_raw(window, "setWindowLevel:", &level, sizeof(level),
                    NULL, 0, NULL, 0, NULL, 0);
    r_msg2_main(window, "setRootViewController:", settingsVC, 0, 0, 0);
    r_msg2_main(window, "setHidden:", 0, 0, 0, 0);
    r_msg2_main(window, "makeKeyAndVisible", 0, 0, 0, 0);

    uint64_t dictCls = r_class("NSMutableDictionary");
    uint64_t state = r_is_objc_ptr(dictCls)
        ? r_msg2_main(dictCls, "dictionary", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(state)) {
        uint64_t retained = r_msg2_main(state, "retain", 0, 0, 0, 0);
        if (r_is_objc_ptr(retained)) state = retained;
        sbis_dict_set(state, "window", window);
        sbis_dict_set(state, "settingsVC", settingsVC);
        sbis_assoc_set(app, "cyanideSBInternalSettingsState", state);
        r_msg2_main(state, "release", 0, 0, 0, 0);
    }
    r_msg2_main(window, "release", 0, 0, 0, 0);
    r_msg2_main(settingsVC, "release", 0, 0, 0, 0);
    log_user("[SBINTERNAL] SpringBoard internal settings shown (%s).\n", source);
    return true;
}
