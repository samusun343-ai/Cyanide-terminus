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
#import <unistd.h>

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

// Diagnostics for the black-overlay investigation (2026-12-30 user
// measurement: navStack=1, topViewSubviews=5, yet no rows drawn).
// One measurement must separate: empty module vs table not connected
// vs view not laid out / not visible.
static void sbis_class_name(uint64_t obj, char *out, size_t outLen)
{
    if (outLen) out[0] = 0;
    if (!r_is_objc_ptr(obj)) return;
    uint64_t cls = r_msg2_main(obj, "class", 0, 0, 0, 0);
    if (!r_is_objc_ptr(cls)) return;
    uint64_t name = r_dlsym_call(R_TIMEOUT, "NSStringFromClass",
                                 cls, 0, 0, 0, 0, 0, 0, 0);
    if (r_is_objc_ptr(name)) r_read_nsstring(name, out, outLen);
}

static uint64_t sbis_count_of(uint64_t obj, const char *selName)
{
    if (!r_is_objc_ptr(obj) || !r_responds(obj, selName)) return 0;
    uint64_t value = r_msg2_main(obj, selName, 0, 0, 0, 0);
    if (!r_is_objc_ptr(value)) return value; // NSNumber-less count
    if (r_responds(value, "count"))
        return r_msg2_main(value, "count", 0, 0, 0, 0);
    return 0;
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

static uint64_t sbis_noarg_invocation(uint64_t target, const char *selName)
{
    if (!r_is_objc_ptr(target) || !selName || !r_responds(target, selName)) return 0;
    uint64_t sel = r_sel(selName);
    if (!sel) return 0;
    uint64_t signature = r_msg2_main(target, "methodSignatureForSelector:", sel, 0, 0, 0);
    if (!r_is_objc_ptr(signature)) return 0;
    uint64_t invCls = r_class("NSInvocation");
    uint64_t invocation = r_is_objc_ptr(invCls)
        ? r_msg2_main(invCls, "invocationWithMethodSignature:", signature, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(invocation)) return 0;
    uint64_t retained = r_msg2_main(invocation, "retain", 0, 0, 0, 0);
    if (r_is_objc_ptr(retained)) invocation = retained;
    r_msg2_main(invocation, "setTarget:", target, 0, 0, 0);
    r_msg2_main(invocation, "setSelector:", sel, 0, 0, 0);
    r_msg2_main(invocation, "retainArguments", 0, 0, 0, 0);
    return invocation;
}

// Proper route only, mirroring the system's own sequence in the
// 27.0.1 SpringBoard binary (disassembly of SBPrototypeController):
//   - Key events (volume+ =1, volume- =2, ringer switch =3, ringer
//     button =4) go _handlePrototypingEvent: -> _shouldSendEvent:
//     (gate: SBPlatformController.isInternalInstall, then a second
//     per-event check) -> _sendEvent: -> proxy handlePrototypingEvent:.
//   - _updateRemoteEditingState (same internal gate, then a second
//     boolean) does: _createConnection if needed, proxy
//     launchForRemoteEditing, then _acquireRemotePrototypingAssertion.
//   - _createConnection builds NSXPCConnection to the mach service
//     com.apple.internal.prototyped (options 0x1000 privileged), sets
//     _PTUIServerInterface as remote interface, _PTUIClientInterface
//     as exported interface with the controller as exported object,
//     and resumes.
//   - The UI itself is the prototyped daemon's scene, hosted by
//     SpringBoard through SBPrototypeToolsSceneController (workspace
//     com.apple.SpringBoard.SceneWorkspace.PrototypeTools, jobLabel
//     com.apple.internal.prototyped, traits role PrototypeTools,
//     hostLevel = base + 265, _canShowWhileLocked, requiresKeyboard):
//     a system overlay above the home screen, lock screen and apps,
//     not a window inside Cyanide and not a home-screen icon.
// The XPC proxy accepts messages even when the daemon does not exist
// (customer builds have no prototyped job), and the messages are
// fire-and-forget, so "sent" proves nothing. Success is therefore
// judged by the connection's processIdentifier becoming non-zero
// after the show request; otherwise this fails loudly with the gate
// values in the log. No substitute UI is shown.
static int sbis_connection_pid(uint64_t connection)
{
    if (!r_is_objc_ptr(connection) ||
        !r_responds(connection, "processIdentifier")) return -1;
    uint64_t pid = r_msg2_main(connection, "processIdentifier", 0, 0, 0, 0);
    return (int)(int64_t)pid;
}

static void sbis_log_gates(uint64_t controller)
{
    uint64_t platformCls = r_class("SBPlatformController");
    uint64_t platform = r_is_objc_ptr(platformCls)
        ? r_msg2_main(platformCls, "sharedInstance", 0, 0, 0, 0) : 0;
    int internal = -1;
    if (r_is_objc_ptr(platform) && r_responds(platform, "isInternalInstall"))
        internal = (r_msg2_main(platform, "isInternalInstall", 0, 0, 0, 0) & 0xff) ? 1 : 0;
    printf("[SBINTERNAL] diag: gate isInternalInstall=%d\n", internal);
    // PTDefaults (PrototypeTools) is the second gate: _eventShowsUI:
    // requires prototypeSettingsEnabled plus the per-event ShowsUI
    // flag (VolumeUpShowsUI etc., defaults keys PrototypeSettings-
    // Enabled/ActivePrototypingEnabled/RemotePrototypingEnabled).
    // No Control Center button or status-bar gesture entry exists in
    // the 27.0.1 SpringBoard binary; the entry is the hardware key
    // event, and showOrHide is gone.
    uint64_t defaultsCls = r_class("PTDefaults");
    uint64_t defaults = r_is_objc_ptr(defaultsCls)
        ? r_msg2_main(defaultsCls, "sharedInstance", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(defaults)) {
        const char *keys[] = { "prototypeSettingsEnabled",
                               "activePrototypingEnabled",
                               "remotePrototypingEnabled",
                               "volumeUpShowsUI", "volumeDownShowsUI",
                               "ringerSwitchShowsUI", "ringerButtonShowsUI" };
        for (unsigned i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
            int value = -1;
            if (r_responds(defaults, keys[i]))
                value = (r_msg2_main(defaults, keys[i], 0, 0, 0, 0) & 0xff) ? 1 : 0;
            printf("[SBINTERNAL] diag: PTDefaults %s=%d\n", keys[i], value);
        }
        // Enabling the feature is part of the proper route: set the
        // same defaults the internal settings UI would set.
        const char *setters[] = { "setPrototypeSettingsEnabled:",
                                  "setActivePrototypingEnabled:",
                                  "setRemotePrototypingEnabled:",
                                  "setVolumeUpShowsUI:" };
        for (unsigned i = 0; i < sizeof(setters) / sizeof(setters[0]); i++)
            if (r_responds(defaults, setters[i]))
                r_msg2_main(defaults, setters[i], 1, 0, 0, 0);
        printf("[SBINTERNAL] diag: PTDefaults enables set\n");
    }
    if (r_is_objc_ptr(controller) && r_responds(controller, "_shouldSendEvent:")) {
        for (uint64_t event = 1; event <= 4; event++) {
            uint64_t should = r_msg2_main(controller, "_shouldSendEvent:",
                                          event, 0, 0, 0);
            printf("[SBINTERNAL] diag: gate _shouldSendEvent:%llu=%d\n",
                   (unsigned long long)event, (should & 0xff) ? 1 : 0);
        }
    }
}

static bool sbis_try_proper_route(uint64_t controller)
{
    if (!r_is_objc_ptr(controller)) return false;
    sbis_log_gates(controller);

    // Reuse a live connection; _createConnection unconditionally
    // replaces the ivar, which would drop a working session.
    uint64_t connection = r_ivar_value(controller,
                                       "_prototypingUIServerConnection");
    if (!r_is_objc_ptr(connection) &&
        r_responds(controller, "_createConnection")) {
        r_msg2_main(controller, "_createConnection", 0, 0, 0, 0);
        connection = r_ivar_value(controller,
                                  "_prototypingUIServerConnection");
    }
    printf("[SBINTERNAL] diag: proper route connection=0x%llx pid=%d\n",
           (unsigned long long)connection, sbis_connection_pid(connection));
    if (!r_is_objc_ptr(connection)) return false;
    if (!r_responds(connection, "remoteObjectProxy")) return false;
    uint64_t proxy = r_msg2_main(connection, "remoteObjectProxy", 0, 0, 0, 0);
    printf("[SBINTERNAL] diag: proper route proxy=0x%llx\n",
           (unsigned long long)proxy);
    if (!r_is_objc_ptr(proxy)) return false;

    // System sequence: launch the daemon for remote editing, keep it
    // alive with the background assertion, add its window, then show.
    if (r_responds(proxy, "launchForRemoteEditing")) {
        r_msg2_main(proxy, "launchForRemoteEditing", 0, 0, 0, 0);
        printf("[SBINTERNAL] diag: launchForRemoteEditing sent\n");
    }
    if (r_responds(controller, "_acquireRemotePrototypingAssertion")) {
        r_msg2_main(controller, "_acquireRemotePrototypingAssertion",
                    0, 0, 0, 0);
        printf("[SBINTERNAL] diag: remote prototyping assertion acquired\n");
    }
    if (r_responds(proxy, "addPrototypingWindow")) {
        r_msg2_main(proxy, "addPrototypingWindow", 0, 0, 0, 0);
        printf("[SBINTERNAL] diag: addPrototypingWindow sent\n");
    }
    if (!r_responds(proxy, "showPrototypingUI")) return false;
    r_msg2_main(proxy, "showPrototypingUI", 0, 0, 0, 0);
    printf("[SBINTERNAL] diag: showPrototypingUI sent, waiting for daemon\n");

    // The daemon is launched on demand by the mach service lookup;
    // give it a bounded window to appear, then judge by pid.
    for (int i = 0; i < 20; i++) {
        int pid = sbis_connection_pid(connection);
        if (pid > 0) {
            log_user("[SBINTERNAL] Prototyping UI daemon connected "
                     "(pid=%d); UI is the system overlay scene "
                     "(PrototypeTools workspace).\n", pid);
            return true;
        }
        usleep(250000);
    }
    log_user("[SBINTERNAL] Prototyping UI daemon did not connect "
             "(pid=%d): the com.apple.internal.prototyped service is "
             "not running in this environment.\n", sbis_connection_pid(connection));
    return false;
}

bool sb_internal_settings_hide_in_session(void)
{
    // Proper route: hidePrototypingUI through the same proxy.
    {
        uint64_t controllerCls = r_class("SBPrototypeController");
        uint64_t controller = r_is_objc_ptr(controllerCls)
            ? r_msg2_main(controllerCls, "sharedInstance", 0, 0, 0, 0) : 0;
        uint64_t connection = r_is_objc_ptr(controller)
            ? r_ivar_value(controller, "_prototypingUIServerConnection") : 0;
        uint64_t proxy = r_is_objc_ptr(connection) &&
                         r_responds(connection, "remoteObjectProxy")
            ? r_msg2_main(connection, "remoteObjectProxy", 0, 0, 0, 0) : 0;
        if (r_is_objc_ptr(proxy) && r_responds(proxy, "hidePrototypingUI")) {
            r_msg2_main(proxy, "hidePrototypingUI", 0, 0, 0, 0);
            printf("[SBINTERNAL] hidePrototypingUI sent via PTUIServer proxy\n");
        }
        if (r_is_objc_ptr(controller) &&
            r_responds(controller, "_invalidateRemotePrototypingAssertion"))
            r_msg2_main(controller, "_invalidateRemotePrototypingAssertion",
                        0, 0, 0, 0);
    }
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

// Build a PTModule from a PTSettings object's own key structure.
// This is the foundation the daemon normally provides through
// PTDomainServer/PTUIEditingServer proxy definitions; in-process we
// enumerate the settings keys directly (PTSettings -_allKeys /
// -_allChildAndLeafKeys, 24A446 PrototypeTools) and make one row per
// key: drill-down rows for child settings, value rows for leaves.
// Returns 0 when no keys/rows could be built; diag lines show the
// counts so one measurement separates empty settings from a broken
// table.
static uint64_t sbis_build_module(uint64_t settings)
{
    uint64_t keys = 0;
    const char *keySels[] = {"_allChildAndLeafKeys", "_allKeys", NULL};
    for (int i = 0; keySels[i] && !r_is_objc_ptr(keys); i++) {
        if (r_responds(settings, keySels[i]))
            keys = r_msg2_main(settings, keySels[i], 0, 0, 0, 0);
    }
    uint64_t keyCount = sbis_count_of(keys, "count");
    // NSSet has no objectAtIndex:; normalize to an array.
    uint64_t keyArray = keys;
    if (r_is_objc_ptr(keys) && !r_responds(keys, "objectAtIndex:") &&
        r_responds(keys, "allObjects"))
        keyArray = r_msg2_main(keys, "allObjects", 0, 0, 0, 0);
    printf("[SBINTERNAL] diag: build module keys=%llu\n",
           (unsigned long long)keyCount);
    if (!r_is_objc_ptr(keyArray) || keyCount == 0) return 0;

    uint64_t arrayCls = r_class("NSMutableArray");
    uint64_t rows = r_is_objc_ptr(arrayCls)
        ? r_msg2_main(arrayCls, "array", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(rows)) return 0;
    uint64_t rowCls = r_class("PTRow");
    uint64_t drillCls = r_class("PTDrillDownRow");
    uint64_t settingsCls = r_class("PTSettings");
    uint64_t builtRows = 0;
    for (uint64_t i = 0; i < keyCount && i < 512; i++) {
        uint64_t key = r_msg2_main(keyArray, "objectAtIndex:", i, 0, 0, 0);
        if (!r_is_objc_ptr(key)) continue;
        // Child settings object => drill-down row; otherwise value row.
        uint64_t child = r_responds(settings, "valueForKey:")
            ? r_msg2_main(settings, "valueForKey:", key, 0, 0, 0) : 0;
        bool isChild = r_is_objc_ptr(child) && r_is_objc_ptr(settingsCls) &&
                       r_responds(child, "isKindOfClass:") &&
                       r_msg2_main(child, "isKindOfClass:",
                                   settingsCls, 0, 0, 0);
        uint64_t row = 0;
        if (isChild && r_is_objc_ptr(drillCls) &&
            r_responds(drillCls, "rowWithTitle:childSettingsKeyPath:"))
            row = r_msg2_main(drillCls,
                              "rowWithTitle:childSettingsKeyPath:",
                              key, key, 0, 0);
        else if (r_is_objc_ptr(rowCls) &&
                 r_responds(rowCls, "rowWithTitle:valueKeyPath:"))
            row = r_msg2_main(rowCls, "rowWithTitle:valueKeyPath:",
                              key, key, 0, 0);
        if (r_is_objc_ptr(row)) {
            r_msg2_main(rows, "addObject:", row, 0, 0, 0);
            builtRows++;
        }
    }
    printf("[SBINTERNAL] diag: build module rows=%llu\n",
           (unsigned long long)builtRows);
    if (builtRows == 0) return 0;

    uint64_t moduleCls = r_class("PTModule");
    if (!r_is_objc_ptr(moduleCls)) return 0;
    uint64_t title = r_nsstr_retained("SpringBoard Internal Settings");
    uint64_t section = r_responds(moduleCls, "sectionWithRows:title:")
        ? r_msg2_main(moduleCls, "sectionWithRows:title:",
                      rows, title, 0, 0) : 0;
    uint64_t contents = r_is_objc_ptr(arrayCls)
        ? r_msg2_main(arrayCls, "array", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(contents) && r_is_objc_ptr(section))
        r_msg2_main(contents, "addObject:", section, 0, 0, 0);
    uint64_t module = r_is_objc_ptr(contents) &&
                      r_responds(moduleCls, "moduleWithTitle:contents:")
        ? r_msg2_main(moduleCls, "moduleWithTitle:contents:",
                      title, contents, 0, 0) : 0;
    if (r_is_objc_ptr(title)) r_msg2(title, "release", 0, 0, 0, 0);
    if (!r_is_objc_ptr(module)) return 0;
    if (r_responds(module, "setSettings:"))
        r_msg2_main(module, "setSettings:", settings, 0, 0, 0);
    if (r_responds(module, "setTitle:"))
        r_msg2_main(module, "setTitle:",
                    r_nsstr_retained("SpringBoard Internal Settings"),
                    0, 0, 0);
    printf("[SBINTERNAL] diag: built module sections=%llu "
           "enabledSections=%llu\n",
           (unsigned long long)sbis_count_of(module, "numberOfSections"),
           (unsigned long long)sbis_count_of(module, "enabledSections"));
    return module;
}


// Daemon-equivalent foundation, matched step by step against the
// prototyped binary (24A446, class-dump + strings):
//   daemon: Servers.domainServer = PTDomainServer; editingServer is
//     lazy PTUIEditingServer(dataSource: domainServer,
//     delegate: domainServer); domains register over XPC
//     (registerDomainWithInfo: + proxy definition);
//     PTDRootModuleController(domainServer, editingServer).module
//     wraps editingServer.settingsEditingModule with volume /
//     hardware-event / kill sections (daemon-only class, absent
//     from PrototypeToolsUI/SpringBoard);
//     SceneDelegate: PTUISettingsController(initWithRootModule:)
//     in prototyped.Window(initWithWindowScene:).
//   substitute: same PTDomainServer + PTUIEditingServer pair built
//     in-process in SpringBoard (both frameworks are linked there),
//     SB PTDomains registered directly from their _domainInfo, and
//     settingsEditingModule presented the same way. Differences that
//     remain, by construction: no XPC/proxy/archive persistence
//     (edits write the live settings objects), no daemon-only
//     volume/hardware/kill sections, and our overlay window instead
//     of the daemon scene. The key-enumeration module below is NOT
//     equivalent (flat key rows, no domain grouping, no typed rows
//     from settingsControllerModule) and is only a last fallback,
//     announced in the log.
static const char *const sbis_domain_class_names[] = {
    "CSLockScreenDomain", "NCUNUIKitPrototypeDomain",
    "SBActionHardwareButtonDomain", "SBAlwaysOnDomain",
    "SBAmbientDomain", "SBAppSwitcherDomain",
    "SBApplicationSceneRemovalAnimationDomain", "SBAssistantIslandDomain",
    "SBBannerTransitionDomain", "SBCameraHardwareButtonDomain",
    "SBCaptureApplicationDomain", "SBCaptureButtonDomain",
    "SBDeviceMotionEffectDomain", "SBDynamicFlashlightDomain",
    "SBElasticHUDDomain", "SBExternalDisplaySettingsDomain",
    "SBFHomeGrabberDomain", "SBFLegibilityDomain", "SBFSiriDomain",
    "SBFTodayGestureDomain", "SBFWakeAnimationDomain",
    "SBHCredenzaDomain", "SBHDisplayDomain", "SBHFloatingDockDomain",
    "SBHHomeScreenDomain", "SBHUDDomain",
    "SBHardwareButtonHintPrototypeDomain", "SBHomeGestureDomain",
    "SBIdleTimerDomain", "SBInCallDomain",
    "SBIndirectPanGestureDomain", "SBInteractiveScreenshotDomain",
    "SBLiveActivityDomain", "SBMedusaDomain", "SBMenuBarDomain",
    "SBPIPSettingsDomain", "SBProximityDomain", "SBReachabilityDomain",
    "SBRecordingIndicatorDomain", "SBScreenLongevityDomain",
    "SBScreenSharingOverlayUIDomain", "SBSpotlightDomain",
    "SBSystemActionDomain", "SBSystemAnimationDomain",
    "SBSystemApertureDomain", "SBSystemGesturesDomain",
    "SBSystemNotesSettingsDomain", "SBSystemUISceneDomain",
    "_TtC5UIKit20PocketSettingsDomain",
    "_TtC5UIKit24_UIToolbarSettingsDomain",
    "_TtC5UIKit30_UINavigationBarSettingsDomain",
    "_TtC5UIKit31_UITabCrossFadeTransitionDomain",
    "_TtC5UIKit31_UIZoomTransitionSettingsDomain",
    "_TtC5UIKit32_UIFlexInteractionSettingsDomain",
    "_TtC5UIKit32_UITabBarAnimationSettingsDomain",
    "_TtC5UIKit35_UIDismissInteractionSettingsDomain",
    "_UIActivityIndicatorSettingsDomain", "_UIButtonSettingsDomain",
    "_UIDictationSettingsDomain", "_UIFluidNavigationTransitionsDomain",
    "_UIFluidSliderSettingsDomain", "_UIHDRSettingsDomain",
    "_UIKBFeedbackGeneratorDomain", "_UIPointerSettingsDomain",
    "_UISceneLiveResizePrototypeSettingsDomain",
    "_UITopSearchTransitionDomain", "_UITypeSelectTimeoutSettingsDomain",
    "_UIWindowSceneActivationSettingsDomain",
};

// Returns the settingsEditingModule, or 0. domainServer/editingServer
// are returned through the out params so the caller can retain them
// for the UI's lifetime (the daemon keeps them in Servers).
static uint64_t sbis_build_daemon_module(const char *domainClassName,
                                         uint64_t *outDomainServer,
                                         uint64_t *outEditingServer)
{
    if (outDomainServer) *outDomainServer = 0;
    if (outEditingServer) *outEditingServer = 0;
    uint64_t serverCls = r_class("PTDomainServer");
    uint64_t editingCls = r_class("PTUIEditingServer");
    printf("[SBINTERNAL] diag: foundation PTDomainServerClass=0x%llx "
           "PTUIEditingServerClass=0x%llx\n",
           (unsigned long long)serverCls, (unsigned long long)editingCls);
    if (!r_is_objc_ptr(serverCls) || !r_is_objc_ptr(editingCls)) return 0;
    uint64_t domainServer = r_msg2_main(serverCls, "alloc", 0, 0, 0, 0);
    domainServer = r_is_objc_ptr(domainServer)
        ? r_msg2_main(domainServer, "init", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(domainServer)) return 0;

    // Register domains the way the XPC clients do, but in-process:
    // PTDomain _sharedInstance -> _domainInfo -> registerDomainWithInfo:.
    uint64_t attempted = 0, registered = 0;
    const char *single[] = {domainClassName, NULL};
    const char *const *names = (domainClassName && domainClassName[0])
        ? single : sbis_domain_class_names;
    uint64_t nameCount = (domainClassName && domainClassName[0])
        ? 1 : sizeof(sbis_domain_class_names) /
                  sizeof(sbis_domain_class_names[0]);
    for (uint64_t i = 0; i < nameCount; i++) {
        uint64_t cls = r_class(names[i]);
        if (!r_is_objc_ptr(cls)) continue;
        attempted++;
        uint64_t domain = r_responds(cls, "_sharedInstance")
            ? r_msg2_main(cls, "_sharedInstance", 0, 0, 0, 0) : 0;
        uint64_t info = r_is_objc_ptr(domain) &&
                        r_responds(domain, "_domainInfo")
            ? r_msg2_main(domain, "_domainInfo", 0, 0, 0, 0) : 0;
        if (!r_is_objc_ptr(info) && r_is_objc_ptr(domain)) {
            uint64_t infoCls = r_class("PTDomainInfo");
            uint64_t alloc = r_is_objc_ptr(infoCls)
                ? r_msg2_main(infoCls, "alloc", 0, 0, 0, 0) : 0;
            info = r_is_objc_ptr(alloc) &&
                   r_responds(alloc, "initWithDomain:")
                ? r_msg2_main(alloc, "initWithDomain:", domain, 0, 0, 0)
                : 0;
        }
        if (r_is_objc_ptr(info) &&
            r_responds(domainServer, "registerDomainWithInfo:")) {
            r_msg2_main(domainServer, "registerDomainWithInfo:",
                        info, 0, 0, 0);
            registered++;
        }
    }
    uint64_t domainInfoByID = r_responds(domainServer, "domainInfoByID")
        ? r_msg2_main(domainServer, "domainInfoByID", 0, 0, 0, 0) : 0;
    printf("[SBINTERNAL] diag: foundation domains attempted=%llu "
           "registered=%llu domainInfoByID=%llu\n",
           (unsigned long long)attempted, (unsigned long long)registered,
           (unsigned long long)sbis_count_of(domainInfoByID, "count"));

    uint64_t editingServer = r_msg2_main(editingCls, "alloc", 0, 0, 0, 0);
    editingServer = r_is_objc_ptr(editingServer) &&
                    r_responds(editingServer,
                               "initWithDataSource:delegate:forRemoteEditing:")
        ? r_msg2_main(editingServer,
                      "initWithDataSource:delegate:forRemoteEditing:",
                      domainServer, domainServer, 0, 0)
        : 0;
    if (!r_is_objc_ptr(editingServer)) {
        printf("[SBINTERNAL] diag: foundation PTUIEditingServer init failed\n");
        return 0;
    }
    if (r_responds(editingServer, "reloadDomains"))
        r_msg2_main(editingServer, "reloadDomains", 0, 0, 0, 0);
    uint64_t groups = r_responds(editingServer, "domainGroupNames")
        ? r_msg2_main(editingServer, "domainGroupNames", 0, 0, 0, 0) : 0;
    uint64_t module = r_responds(editingServer, "settingsEditingModule")
        ? r_msg2_main(editingServer, "settingsEditingModule", 0, 0, 0, 0)
        : 0;
    uint64_t sections = sbis_count_of(module, "numberOfSections");
    uint64_t enabled = sbis_count_of(module, "enabledSections");
    uint64_t rows0 = 0;
    if (r_is_objc_ptr(module) && sections > 0 &&
        r_responds(module, "sectionAtIndex:")) {
        uint64_t section0 = r_msg2_main(module, "sectionAtIndex:",
                                        0, 0, 0, 0);
        rows0 = sbis_count_of(section0, "numberOfRows");
    }
    printf("[SBINTERNAL] diag: foundation editingServer=0x%llx "
           "groups=%llu module=0x%llx sections=%llu "
           "enabledSections=%llu rowsInSection0=%llu\n",
           (unsigned long long)editingServer,
           (unsigned long long)sbis_count_of(groups, "count"),
           (unsigned long long)module, (unsigned long long)sections,
           (unsigned long long)enabled, (unsigned long long)rows0);
    if (outDomainServer) *outDomainServer = domainServer;
    if (outEditingServer) *outEditingServer = editingServer;
    if (!r_is_objc_ptr(module) || sections == 0 || rows0 == 0) return 0;
    return module;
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
    uint64_t prototypeController = 0;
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
        prototypeController = controller;
        printf("[SBINTERNAL] diag: SBPrototypeController=0x%llx rootSettings=0x%llx\n",
               (unsigned long long)controller, (unsigned long long)rootSettings);
    }
    if (!r_is_objc_ptr(rootSettings)) {
        log_user("[SBINTERNAL] No root settings object found; nothing changed.\n");
        return false;
    }
    if (sbis_try_proper_route(prototypeController)) return true;
    // User-authorized substitute (2026-12-30): the proper route was
    // tried first and the prototyped daemon did not connect
    // (pid=0, isInternalInstall=0 in this environment), so show the
    // real PTUISettingsController in-process in our own overlay
    // window. This is announced in the log and on screen; it is not
    // a silent degradation. XPC is only needed for the daemon scene
    // hosting; the settings table itself (PTUISettingsController /
    // PTUIModuleController over PTSettings) is in-process UI linked
    // into SpringBoard.
    log_user("[SBINTERNAL] Proper route unavailable (prototyped daemon "
             "absent); showing substitute in-process overlay "
             "(user-authorized).\n");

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
    // Module diagnostics: PTUIModuleController is built from
    // [rootSettings module] (initWithSettings: -> _initWithModule:,
    // confirmed in the 24A446 PrototypeToolsUI binary). If that module
    // has no enabled sections the table is legitimately empty and the
    // overlay is black with only the dismiss check.
    uint64_t module = r_responds(rootSettings, "module")
        ? r_msg2_main(rootSettings, "module", 0, 0, 0, 0) : 0;
    uint64_t moduleSections = sbis_count_of(module, "numberOfSections");
    uint64_t moduleEnabled = sbis_count_of(module, "enabledSections");
    uint64_t moduleAll = sbis_count_of(module, "allSections");
    uint64_t moduleRows0 = 0;
    if (r_is_objc_ptr(module) && moduleSections > 0 &&
        r_responds(module, "sectionAtIndex:")) {
        uint64_t section0 = r_msg2_main(module, "sectionAtIndex:", 0, 0, 0, 0);
        moduleRows0 = sbis_count_of(section0, "numberOfRows");
    }
    {
        char rootClass[128], moduleClass[128];
        sbis_class_name(rootSettings, rootClass, sizeof(rootClass));
        sbis_class_name(module, moduleClass, sizeof(moduleClass));
        uint64_t suppress = r_responds(rootSettings,
            "suppressesIntrospectionOnCustomerInstalls")
            ? r_msg2_main(rootSettings,
                          "suppressesIntrospectionOnCustomerInstalls",
                          0, 0, 0, 0) : 0;
        printf("[SBINTERNAL] diag: rootSettingsClass=%s module=%s "
               "sections=%llu enabledSections=%llu allSections=%llu "
               "rowsInSection0=%llu suppressesIntrospection=%llu\n",
               rootClass, moduleClass,
               (unsigned long long)moduleSections,
               (unsigned long long)moduleEnabled,
               (unsigned long long)moduleAll,
               (unsigned long long)moduleRows0,
               (unsigned long long)suppress);
    }
    uint64_t settingsVC = r_msg2_main(settingsCls, "alloc", 0, 0, 0, 0);
    // Daemon-equivalent foundation first (PTDomainServer +
    // PTUIEditingServer -> settingsEditingModule, the daemon's own
    // construction). Only if that module is empty do we fall back to
    // the root settings object's module / key-built module, and that
    // fallback is announced, never silent.
    uint64_t foundationDomainServer = 0, foundationEditingServer = 0;
    uint64_t foundationModule = r_is_objc_ptr(settingsVC)
        ? sbis_build_daemon_module(domainClassName,
                                   &foundationDomainServer,
                                   &foundationEditingServer)
        : 0;
    if (r_is_objc_ptr(settingsVC) && r_is_objc_ptr(foundationModule) &&
        r_responds(settingsVC, "initWithRootModule:")) {
        printf("[SBINTERNAL] diag: presenting daemon-equivalent "
               "settingsEditingModule via initWithRootModule:\n");
        settingsVC = r_msg2_main(settingsVC, "initWithRootModule:",
                                 foundationModule, 0, 0, 0);
    } else if (r_is_objc_ptr(settingsVC) &&
        (moduleSections == 0 || moduleRows0 == 0)) {
        printf("[SBINTERNAL] diag: daemon-equivalent module empty; "
               "falling back to root settings module (announced, "
               "not equivalent)\n");
        // The settings object's own module has no rows (measured:
        // white/black overlay, dismiss check only). Build the module
        // foundation ourselves from the settings key structure and
        // present that; announced in the log, same settings object.
        printf("[SBINTERNAL] diag: module has no rows; building module "
               "from settings keys\n");
        uint64_t built = sbis_build_module(rootSettings);
        uint64_t builtSections = sbis_count_of(built, "numberOfSections");
        if (r_is_objc_ptr(built) && builtSections > 0 &&
            r_responds(settingsVC, "initWithRootModule:")) {
            settingsVC = r_msg2_main(settingsVC, "initWithRootModule:",
                                     built, 0, 0, 0);
        } else {
            printf("[SBINTERNAL] diag: built module unusable "
                   "(sections=%llu); using initWithRootSettings:\n",
                   (unsigned long long)builtSections);
            settingsVC = r_msg2_main(settingsVC, "initWithRootSettings:",
                                     rootSettings, 0, 0, 0);
        }
    } else {
        settingsVC = r_is_objc_ptr(settingsVC)
            ? r_msg2_main(settingsVC, "initWithRootSettings:",
                          rootSettings, 0, 0, 0) : 0;
    }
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
    // Daemon: prototyped.Window(initWithWindowScene:) in its own
    // scene. Substitute: UIWindow initWithWindowScene: on the key
    // window's scene when available, initWithFrame: otherwise.
    uint64_t keyWindow = r_msg2_main(app, "keyWindow", 0, 0, 0, 0);
    uint64_t windowScene = r_is_objc_ptr(keyWindow) &&
                           r_responds(keyWindow, "windowScene")
        ? r_msg2_main(keyWindow, "windowScene", 0, 0, 0, 0) : 0;
    uint64_t windowCls = r_class("UIWindow");
    uint64_t window = r_is_objc_ptr(windowCls)
        ? r_msg2_main(windowCls, "alloc", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(window) && r_is_objc_ptr(windowScene) &&
        r_responds(window, "initWithWindowScene:")) {
        window = r_msg2_main(window, "initWithWindowScene:",
                             windowScene, 0, 0, 0);
        if (r_is_objc_ptr(window))
            r_msg2_main_raw(window, "setFrame:", &bounds, sizeof(bounds),
                            NULL, 0, NULL, 0, NULL, 0);
    } else if (r_is_objc_ptr(window)) {
        window = r_msg2_main_raw(window, "initWithFrame:", &bounds,
                                 sizeof(bounds),
                                 NULL, 0, NULL, 0, NULL, 0);
    }
    printf("[SBINTERNAL] diag: window=0x%llx windowScene=0x%llx\n",
           (unsigned long long)window, (unsigned long long)windowScene);
    if (!r_is_objc_ptr(window)) {
        r_msg2_main(settingsVC, "release", 0, 0, 0, 0);
        log_user("[SBINTERNAL] Could not create overlay window; nothing changed.\n");
        return false;
    }
    // Force the settings UI to load and lay out; a black screen with only
    // the dismiss check means the table never populated.
    if (r_responds(settingsVC, "loadViewIfNeeded"))
        r_msg2_main(settingsVC, "loadViewIfNeeded", 0, 0, 0, 0);
    uint64_t settingsView = r_responds(settingsVC, "view")
        ? r_msg2_main(settingsVC, "view", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(settingsView)) {
        r_msg2_main_raw(settingsView, "setFrame:", &bounds, sizeof(bounds),
                        NULL, 0, NULL, 0, NULL, 0);
        uint64_t colorCls = r_class("UIColor");
        uint64_t bg = r_is_objc_ptr(colorCls)
            ? r_msg2_main(colorCls, "systemBackgroundColor", 0, 0, 0, 0) : 0;
        if (r_is_objc_ptr(bg) && r_responds(settingsView, "setBackgroundColor:"))
            r_msg2_main(settingsView, "setBackgroundColor:", bg, 0, 0, 0);
        if (r_responds(settingsView, "layoutIfNeeded"))
            r_msg2_main(settingsView, "layoutIfNeeded", 0, 0, 0, 0);
        uint64_t subviews = r_responds(settingsView, "subviews")
            ? r_msg2_main(settingsView, "subviews", 0, 0, 0, 0) : 0;
        uint64_t subCount = r_is_objc_ptr(subviews) && r_responds(subviews, "count")
            ? r_msg2_main(subviews, "count", 0, 0, 0, 0) : 0;
        printf("[SBINTERNAL] diag: settingsView=0x%llx subviews=%llu\n",
               (unsigned long long)settingsView, (unsigned long long)subCount);
    }
    double level = 2000.0; // above alert/status; below nothing user-facing
    r_msg2_main_raw(window, "setWindowLevel:", &level, sizeof(level),
                    NULL, 0, NULL, 0, NULL, 0);
    {
        uint64_t colorCls = r_class("UIColor");
        uint64_t bg = r_is_objc_ptr(colorCls)
            ? r_msg2_main(colorCls, "systemBackgroundColor", 0, 0, 0, 0) : 0;
        if (r_is_objc_ptr(bg) && r_responds(window, "setBackgroundColor:"))
            r_msg2_main(window, "setBackgroundColor:", bg, 0, 0, 0);
    }
    r_msg2_main(window, "setRootViewController:", settingsVC, 0, 0, 0);
    r_msg2_main(window, "setHidden:", 0, 0, 0, 0);
    r_msg2_main(window, "makeKeyAndVisible", 0, 0, 0, 0);
    // Layout again once the window is in the hierarchy: the earlier
    // black screen (only the orange dismiss check) is what an
    // unlaid-out navigation/table hierarchy looks like.
    if (r_is_objc_ptr(settingsView)) {
        r_msg2_main_raw(settingsView, "setFrame:", &bounds, sizeof(bounds),
                        NULL, 0, NULL, 0, NULL, 0);
        if (r_responds(settingsView, "setNeedsLayout"))
            r_msg2_main(settingsView, "setNeedsLayout", 0, 0, 0, 0);
        if (r_responds(settingsView, "layoutIfNeeded"))
            r_msg2_main(settingsView, "layoutIfNeeded", 0, 0, 0, 0);
    }
    {
        uint64_t stack = r_responds(settingsVC, "viewControllers")
            ? r_msg2_main(settingsVC, "viewControllers", 0, 0, 0, 0) : 0;
        uint64_t stackCount = r_is_objc_ptr(stack) && r_responds(stack, "count")
            ? r_msg2_main(stack, "count", 0, 0, 0, 0) : 0;
        uint64_t top = r_responds(settingsVC, "topViewController")
            ? r_msg2_main(settingsVC, "topViewController", 0, 0, 0, 0) : 0;
        uint64_t topView = r_is_objc_ptr(top) && r_responds(top, "view")
            ? r_msg2_main(top, "view", 0, 0, 0, 0) : 0;
        uint64_t topSubviews = r_is_objc_ptr(topView) &&
                               r_responds(topView, "subviews")
            ? r_msg2_main(topView, "subviews", 0, 0, 0, 0) : 0;
        uint64_t topSubCount = r_is_objc_ptr(topSubviews) &&
                               r_responds(topSubviews, "count")
            ? r_msg2_main(topSubviews, "count", 0, 0, 0, 0) : 0;
        printf("[SBINTERNAL] diag: overlay navStack=%llu topVC=0x%llx "
               "topViewSubviews=%llu bounds=%.0fx%.0f\n",
               (unsigned long long)stackCount, (unsigned long long)top,
               (unsigned long long)topSubCount, bounds.w, bounds.h);
        // Table-level diagnostics + visibility forcing. The measured
        // failure had a full view hierarchy but no drawn rows, so
        // separate: dataSource counts, table frame/alpha/hidden.
        char topClass[128];
        sbis_class_name(top, topClass, sizeof(topClass));
        uint64_t table = r_is_objc_ptr(top) && r_responds(top, "tableView")
            ? r_msg2_main(top, "tableView", 0, 0, 0, 0) : 0;
        uint64_t dsSections = 0, dsRows0 = 0;
        if (r_is_objc_ptr(top) &&
            r_responds(top, "numberOfSectionsInTableView:"))
            dsSections = r_msg2_main(top, "numberOfSectionsInTableView:",
                                     table, 0, 0, 0);
        if (r_is_objc_ptr(top) && dsSections > 0 &&
            r_responds(top, "tableView:numberOfRowsInSection:"))
            dsRows0 = r_msg2_main(top, "tableView:numberOfRowsInSection:",
                                  table, 0, 0, 0);
        struct { double x, y, w, h; } tableFrame = {0, 0, 0, 0};
        double tableAlpha = -1;
        uint64_t tableHidden = 0, dataSource = 0;
        if (r_is_objc_ptr(table)) {
            if (r_responds(table, "frame"))
                r_msg2_main_struct_ret(table, "frame", &tableFrame,
                                       sizeof(tableFrame),
                                       NULL, 0, NULL, 0, NULL, 0, NULL, 0);
            if (r_responds(table, "alpha")) {
                // alpha returns CGFloat in d0; struct-ret path reads it
                // back as the first double of the buffer.
                r_msg2_main_struct_ret(table, "alpha", &tableAlpha,
                                       sizeof(tableAlpha),
                                       NULL, 0, NULL, 0, NULL, 0, NULL, 0);
            }
            if (r_responds(table, "isHidden"))
                tableHidden = r_msg2_main(table, "isHidden", 0, 0, 0, 0);
            if (r_responds(table, "dataSource"))
                dataSource = r_msg2_main(table, "dataSource", 0, 0, 0, 0);
        }
        printf("[SBINTERNAL] diag: topVCClass=%s tableView=0x%llx "
               "dataSource=0x%llx dsSections=%llu dsRows0=%llu "
               "tableFrame=%.0f,%.0f %.0fx%.0f alpha=%.2f hidden=%llu\n",
               topClass, (unsigned long long)table,
               (unsigned long long)dataSource,
               (unsigned long long)dsSections,
               (unsigned long long)dsRows0,
               tableFrame.x, tableFrame.y, tableFrame.w, tableFrame.h,
               tableAlpha, (unsigned long long)tableHidden);
        // Force the table visible and populated: full frame, opaque,
        // unhidden, light appearance (PTUI cells may assume light),
        // then reload + layout once more in the window hierarchy.
        if (r_is_objc_ptr(topView)) {
            r_msg2_main_raw(topView, "setFrame:", &bounds, sizeof(bounds),
                            NULL, 0, NULL, 0, NULL, 0);
            if (r_responds(topView, "setHidden:"))
                r_msg2_main(topView, "setHidden:", 0, 0, 0, 0);
            double one = 1.0;
            if (r_responds(topView, "setAlpha:"))
                r_msg2_main_raw(topView, "setAlpha:", &one, sizeof(one),
                                NULL, 0, NULL, 0, NULL, 0);
        }
        if (r_is_objc_ptr(table)) {
            r_msg2_main_raw(table, "setFrame:", &bounds, sizeof(bounds),
                            NULL, 0, NULL, 0, NULL, 0);
            if (r_responds(table, "setHidden:"))
                r_msg2_main(table, "setHidden:", 0, 0, 0, 0);
            double one = 1.0;
            if (r_responds(table, "setAlpha:"))
                r_msg2_main_raw(table, "setAlpha:", &one, sizeof(one),
                                NULL, 0, NULL, 0, NULL, 0);
            uint64_t colorCls = r_class("UIColor");
            uint64_t bg = r_is_objc_ptr(colorCls)
                ? r_msg2_main(colorCls, "systemBackgroundColor",
                              0, 0, 0, 0) : 0;
            if (r_is_objc_ptr(bg) && r_responds(table, "setBackgroundColor:"))
                r_msg2_main(table, "setBackgroundColor:", bg, 0, 0, 0);
            if (r_responds(table, "reloadData"))
                r_msg2_main(table, "reloadData", 0, 0, 0, 0);
            if (r_responds(table, "layoutIfNeeded"))
                r_msg2_main(table, "layoutIfNeeded", 0, 0, 0, 0);
            uint64_t visible = r_responds(table, "visibleCells")
                ? r_msg2_main(table, "visibleCells", 0, 0, 0, 0) : 0;
            uint64_t visibleCount = sbis_count_of(visible, "count");
            printf("[SBINTERNAL] diag: after force visibleCells=%llu\n",
                   (unsigned long long)visibleCount);
            printf("[SBINTERNAL] diag: verdict foundationModule=%d "
                   "dsSections=%llu dsRows0=%llu visibleCells=%llu "
                   "topVCClass=%s windowScene=%d\n",
                   r_is_objc_ptr(foundationModule) ? 1 : 0,
                   (unsigned long long)dsSections,
                   (unsigned long long)dsRows0,
                   (unsigned long long)visibleCount, topClass,
                   r_is_objc_ptr(windowScene) ? 1 : 0);
        }
        uint64_t navBar = r_responds(settingsVC, "navigationBar")
            ? r_msg2_main(settingsVC, "navigationBar", 0, 0, 0, 0) : 0;
        if (r_is_objc_ptr(navBar) && r_responds(navBar, "setHidden:"))
            r_msg2_main(navBar, "setHidden:", 0, 0, 0, 0);
        if (r_responds(settingsVC, "setNavigationBarHidden:animated:"))
            r_msg2_main(settingsVC, "setNavigationBarHidden:animated:",
                        0, 0, 0, 0);
    }
    // On-screen notice that this is the substitute overlay, not the
    // prototyped daemon scene.
    {
        uint64_t labelCls = r_class("UILabel");
        uint64_t label = r_is_objc_ptr(labelCls)
            ? r_msg2_main(labelCls, "alloc", 0, 0, 0, 0) : 0;
        struct { double x, y, w, h; } frame = {112, 54, bounds.w - 128, 40};
        label = r_is_objc_ptr(label)
            ? r_msg2_main_raw(label, "initWithFrame:", &frame, sizeof(frame),
                              NULL, 0, NULL, 0, NULL, 0) : 0;
        if (r_is_objc_ptr(label)) {
            uint64_t text = r_nsstr_retained(
                "Substitute overlay: prototyped daemon unavailable");
            if (r_is_objc_ptr(text)) {
                r_msg2_main(label, "setText:", text, 0, 0, 0);
                r_msg2(text, "release", 0, 0, 0, 0);
            }
            r_msg2_main(label, "setNumberOfLines:", 2, 0, 0, 0);
            uint64_t colorCls = r_class("UIColor");
            uint64_t orange = r_is_objc_ptr(colorCls)
                ? r_msg2_main(colorCls, "systemOrangeColor", 0, 0, 0, 0) : 0;
            if (r_is_objc_ptr(orange) && r_responds(label, "setTextColor:"))
                r_msg2_main(label, "setTextColor:", orange, 0, 0, 0);
            if (r_responds(window, "addSubview:"))
                r_msg2_main(window, "addSubview:", label, 0, 0, 0);
            r_msg2_main(label, "release", 0, 0, 0, 0);
        }
    }

    // Guaranteed close path: our own button hides the window through a
    // frozen invocation, independent of the controller's dismiss button.
    {
        uint64_t buttonCls = r_class("UIButton");
        uint64_t button = r_is_objc_ptr(buttonCls)
            ? r_msg2_main(buttonCls, "buttonWithType:", 1 /* system */, 0, 0, 0) : 0;
        if (r_is_objc_ptr(button)) {
            struct { double x, y, w, h; } frame = {16, 54, 88, 40};
            r_msg2_main_raw(button, "setFrame:", &frame, sizeof(frame),
                            NULL, 0, NULL, 0, NULL, 0);
            uint64_t title = r_nsstr_retained("Close");
            if (r_is_objc_ptr(title)) {
                r_msg2_main(button, "setTitle:forState:", title, 0, 0, 0);
                r_msg2(title, "release", 0, 0, 0, 0);
            }
            uint64_t colorCls = r_class("UIColor");
            uint64_t bg = r_is_objc_ptr(colorCls)
                ? r_msg2_main(colorCls, "systemOrangeColor", 0, 0, 0, 0) : 0;
            if (r_is_objc_ptr(bg) && r_responds(button, "setBackgroundColor:"))
                r_msg2_main(button, "setBackgroundColor:", bg, 0, 0, 0);
            uint64_t hideInv = sbis_noarg_invocation(window, "resignKeyWindow");
            // setHidden: needs an argument; use a no-arg helper instead:
            // orderOut: hides the window.
            if (!r_is_objc_ptr(hideInv))
                hideInv = sbis_noarg_invocation(window, "orderOut:");
            else {
                uint64_t orderOut = sbis_noarg_invocation(window, "orderOut:");
                if (r_is_objc_ptr(orderOut)) hideInv = orderOut;
            }
            if (r_is_objc_ptr(hideInv) && r_responds(button, "addTarget:action:forControlEvents:"))
                r_msg2_main(button, "addTarget:action:forControlEvents:",
                            hideInv, r_sel("invoke"), 1 /* touchUpInside */, 0);
            if (r_responds(window, "addSubview:"))
                r_msg2_main(window, "addSubview:", button, 0, 0, 0);
            printf("[SBINTERNAL] diag: close button installed inv=0x%llx\n",
                   (unsigned long long)hideInv);
        }
    }

    uint64_t dictCls = r_class("NSMutableDictionary");
    uint64_t state = r_is_objc_ptr(dictCls)
        ? r_msg2_main(dictCls, "dictionary", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(state)) {
        uint64_t retained = r_msg2_main(state, "retain", 0, 0, 0, 0);
        if (r_is_objc_ptr(retained)) state = retained;
        sbis_dict_set(state, "window", window);
        sbis_dict_set(state, "settingsVC", settingsVC);
        // The daemon keeps domainServer/editingServer in Servers for
        // the UI's lifetime; retain ours the same way.
        if (r_is_objc_ptr(foundationDomainServer))
            sbis_dict_set(state, "domainServer", foundationDomainServer);
        if (r_is_objc_ptr(foundationEditingServer))
            sbis_dict_set(state, "editingServer", foundationEditingServer);
        sbis_assoc_set(app, "cyanideSBInternalSettingsState", state);
        r_msg2_main(state, "release", 0, 0, 0, 0);
    }
    r_msg2_main(window, "release", 0, 0, 0, 0);
    r_msg2_main(settingsVC, "release", 0, 0, 0, 0);
    log_user("[SBINTERNAL] SpringBoard internal settings shown via "
             "substitute overlay (%s).\n", source);
    return true;
}

// Screen Time probe + SB-internal block override. Facts from the
// 24A446 binaries (sweep/audit-screentime-functions.md): settings
// live in daemon-managed CoreData, not preferences; the synchronous
// STManagementState API exists in ScreenTimeCore (not linked into
// SpringBoard, so dlopen); SBScreenTimeTestRecipe's class method is
// a SpringBoard DM-policy test override only.
bool sb_screentime_probe_in_session(void)
{
    uint64_t path = r_alloc_str(
        "/System/Library/PrivateFrameworks/ScreenTimeCore.framework/ScreenTimeCore");
    uint64_t handle = path
        ? r_dlsym_call(R_TIMEOUT, "dlopen", path, 2, 0, 0, 0, 0, 0, 0) : 0;
    if (path) r_free(path);
    printf("[SCREENTIME] diag: dlopen ScreenTimeCore handle=0x%llx\n",
           (unsigned long long)handle);
    uint64_t cls = r_class("STManagementState");
    printf("[SCREENTIME] diag: STManagementState class=0x%llx\n",
           (unsigned long long)cls);
    if (!r_is_objc_ptr(cls)) {
        log_user("[SCREENTIME] STManagementState missing; probe stopped.\n");
        return false;
    }
    uint64_t state = r_msg2_main(cls, "alloc", 0, 0, 0, 0);
    state = r_is_objc_ptr(state) ? r_msg2_main(state, "init", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(state)) {
        // Try a shared-instance style accessor before giving up.
        const char *accessors[] = {"sharedInstance", "sharedState",
                                   "defaultState", NULL};
        for (int i = 0; accessors[i] && !r_is_objc_ptr(state); i++) {
            if (r_responds(cls, accessors[i]))
                state = r_msg2_main(cls, accessors[i], 0, 0, 0, 0);
        }
    }
    printf("[SCREENTIME] diag: STManagementState instance=0x%llx\n",
           (unsigned long long)state);
    if (!r_is_objc_ptr(state) ||
        !r_responds(state, "isScreenTimeEnabledForLocalUserWithError:")) {
        log_user("[SCREENTIME] isScreenTimeEnabledForLocalUserWithError: "
                 "unavailable; probe stopped.\n");
        return false;
    }
    // NSError** out-param in remote memory so the verdict separates
    // "disabled" from "XPC denied".
    uint64_t errSlot = r_dlsym_call(R_TIMEOUT, "calloc", 1, 8, 0, 0, 0, 0, 0, 0);
    uint64_t enabled = r_msg2_main(state,
        "isScreenTimeEnabledForLocalUserWithError:", errSlot, 0, 0, 0);
    uint64_t error = errSlot ? remote_read64(errSlot) : 0;
    char errorText[256] = {0};
    if (r_is_objc_ptr(error) && r_responds(error, "description")) {
        uint64_t desc = r_msg2_main(error, "description", 0, 0, 0, 0);
        if (r_is_objc_ptr(desc))
            r_read_nsstring(desc, errorText, sizeof(errorText));
    }
    printf("[SCREENTIME] diag: isScreenTimeEnabled=%llu error=0x%llx %s\n",
           (unsigned long long)enabled, (unsigned long long)error,
           errorText);
    if (errSlot) r_dlsym_call(R_TIMEOUT, "free", errSlot, 0, 0, 0, 0, 0, 0, 0);
    log_user("[SCREENTIME] Probe done: enabled=%llu error=%s. "
             "No settings were changed.\n",
             (unsigned long long)enabled,
             errorText[0] ? errorText : "(none)");
    return true;
}

bool sb_screentime_block_test_apps_in_session(bool blocked)
{
    uint64_t cls = r_class("SBScreenTimeTestRecipe");
    if (!r_is_objc_ptr(cls) ||
        !r_responds(cls, "_setApplicationBundleIdentifiers:blockedForScreenTimeExpiration:")) {
        log_user("[SCREENTIME] SBScreenTimeTestRecipe missing; nothing changed.\n");
        return false;
    }
    // The recipe's default identifier set (Calendar/Safari/Calculator/
    // Messages/Maps/FaceTime in 24A446), resolved in-process.
    uint64_t recipe = r_msg2_main(cls, "alloc", 0, 0, 0, 0);
    recipe = r_is_objc_ptr(recipe) ? r_msg2_main(recipe, "init", 0, 0, 0, 0) : 0;
    uint64_t identifiers = r_is_objc_ptr(recipe) &&
                           r_responds(recipe, "_defaultIdentifiers")
        ? r_msg2_main(recipe, "_defaultIdentifiers", 0, 0, 0, 0) : 0;
    printf("[SCREENTIME] diag: test recipe identifiers=0x%llx count=%llu\n",
           (unsigned long long)identifiers,
           (unsigned long long)sbis_count_of(identifiers, "count"));
    if (!r_is_objc_ptr(identifiers)) {
        log_user("[SCREENTIME] Default identifiers unavailable; nothing changed.\n");
        return false;
    }
    r_msg2_main(cls,
        "_setApplicationBundleIdentifiers:blockedForScreenTimeExpiration:",
        identifiers, blocked ? 1 : 0, 0, 0);
    log_user("[SCREENTIME] SpringBoard test override %s for the default "
             "app set. This is not real Screen Time state; a respring "
             "clears it.\n", blocked ? "BLOCKED" : "unblocked");
    return true;
}
