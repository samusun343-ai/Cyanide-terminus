//
//  sb_internal_settings.h
//  Cyanide
//
//  Shows SpringBoard's own internal/prototype settings UI, from the real
//  iOS 27.0.1 (24A446) SpringBoard binary: SBPrototypeController and
//  SBRootSettings still exist there, and PrototypeToolsUI (linked into
//  SpringBoard) provides PTUISettingsController initWithRootSettings:.
//  This is not the MobileGestalt internal-features flag path.
//

#ifndef sb_internal_settings_h
#define sb_internal_settings_h

#import <stdbool.h>
#import <stddef.h>

// Present the internal settings UI in a SpringBoard overlay window.
// domainClassName: optional PTDomain subclass name (e.g. "SBAppSwitcherDomain")
// whose +rootSettings is shown instead of SBPrototypeController's rootSettings;
// NULL shows the SpringBoard root settings.
bool sb_internal_settings_show_in_session(const char *domainClassName);
bool sb_internal_settings_hide_in_session(void);
void sb_internal_settings_forget_remote_state(void);

// Screen Time settings (24A446, user request 2026-12-30): real
// settings live in the ScreenTimeAgent / ScreenTimeSettingsAgent
// daemons (CoreData), never in preferences. The synchronous client
// APIs in ScreenTimeCore are driven from inside SpringBoard, so the
// XPC audit token is SpringBoard's. That token reaching
// com.apple.ScreenTimeAgent.private is stock behaviour: ScreenTimeUI
// (linked into SpringBoard) connects to that service for lockout
// passcode entry (STRemotePasscodeController). The newer
// ScreenTimeSettingsServiceClient (verifyPIN:/setPasscode:/
// clearPasscodeWithError:, all synchronous) talks to
// com.apple.ScreenTimeSettingsAgent.private. SpringBoard.app holds
// both com.apple.private.screen-time and
// com.apple.private.screen-time-settings (24A446 entitlements,
// 543 keys) plus the mach-lookup exception for that service; every
// write is still verified by
// readback and failures are reported, never silently substituted.
// Passcodes are never stored or logged.
typedef struct {
    bool ok;                 // at least the private-service read worked
    int enabled;             // -1 unknown, else 0/1
    int passcodeSet;
    int needsPasscode;
    int appWebsiteActivity;
    int newPasscodeConfigured;
    int communicationSafety;
    int contentPrivacy;
    long communicationPolicy;        // -999 unknown
    long communicationWhileLimited;
    long shareAcrossDevices;
    char summary[640];
    char error[256];
} ScreenTimeSettingsState;
bool sb_screentime_read_state_in_session(ScreenTimeSettingsState *out);
bool sb_screentime_probe_in_session(void);
// currentPin may be NULL only when no passcode is set. newPin is the
// user's own new Screen Time passcode for this device.
bool sb_screentime_change_passcode_in_session(const char *currentPin,
                                              const char *newPin,
                                              char *errorOut,
                                              size_t errorOutLen);
bool sb_screentime_clear_passcode_in_session(const char *currentPin,
                                             char *errorOut,
                                             size_t errorOutLen);
bool sb_screentime_set_enabled_in_session(bool enabled, char *errorOut,
                                          size_t errorOutLen);
bool sb_screentime_set_app_website_activity_in_session(bool enabled,
                                                       char *errorOut,
                                                       size_t errorOutLen);
bool sb_screentime_set_web_filter_state_in_session(unsigned long long state,
                                                   char *errorOut,
                                                   size_t errorOutLen);
bool sb_screentime_set_share_across_devices_in_session(bool enabled,
                                                       char *errorOut,
                                                       size_t errorOutLen);
bool sb_screentime_set_communication_safety_in_session(bool enabled,
                                                       char *errorOut,
                                                       size_t errorOutLen);
// SpringBoard-internal app block override via SBScreenTimeTestRecipe
// (DM policy test override). This is NOT real Screen Time state: it
// does not touch ScreenTimeAgent or the settings store, and a
// respring clears it. Blocks/unblocks the recipe's default app set.
bool sb_screentime_block_test_apps_in_session(bool blocked);

#endif /* sb_internal_settings_h */
