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

// Present the internal settings UI in a SpringBoard overlay window.
// domainClassName: optional PTDomain subclass name (e.g. "SBAppSwitcherDomain")
// whose +rootSettings is shown instead of SBPrototypeController's rootSettings;
// NULL shows the SpringBoard root settings.
bool sb_internal_settings_show_in_session(const char *domainClassName);
bool sb_internal_settings_hide_in_session(void);
void sb_internal_settings_forget_remote_state(void);

// Screen Time function probe (24A446): dlopen ScreenTimeCore inside
// SpringBoard and call STManagementState's synchronous
// isScreenTimeEnabledForLocalUserWithError:. Whether SpringBoard's
// audit token may reach the ScreenTimeAgent mach service decides
// whether real Downtime/App Limits/etc. control is possible at all.
// Read-only; logs [SCREENTIME] diag lines.
bool sb_screentime_probe_in_session(void);
// SpringBoard-internal app block override via SBScreenTimeTestRecipe
// (DM policy test override). This is NOT real Screen Time state: it
// does not touch ScreenTimeAgent or the settings store, and a
// respring clears it. Blocks/unblocks the recipe's default app set.
bool sb_screentime_block_test_apps_in_session(bool blocked);

#endif /* sb_internal_settings_h */
