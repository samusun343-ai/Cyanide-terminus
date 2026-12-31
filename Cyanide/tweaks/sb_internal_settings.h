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
// PTDomain curation Phase A: read-only probe. Reads the 29 curated
// properties in pt_domain_catalog.h from their live settings objects
// (+[<Domain> rootSettings], or SBPrototypeController.rootSettings
// for the root entry) and logs "[PTCUR] <domain>.<child>.<prop>=
// <value> rootClass=<name> targetClass=<name>" per property, plus a
// read/missing summary. Sends no setter and writes nothing; a
// missing class/child/getter is logged as missing, never guessed.
// Returns true when at least one curated property was read. Whether
// +rootSettings returns the object SpringBoard actually consumes is
// exactly what this probe's log is meant to settle on device.
bool sb_internal_pt_curated_probe_in_session(void);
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
    bool ok;                 // at least one of the 10 values was read
                             // (partial success counts; see summary)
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
    char detail[1400];   // restrictions/downtime detail read (no secrets)
    char error[256];
} ScreenTimeSettingsState;
bool sb_screentime_read_state_in_session(ScreenTimeSettingsState *out);
bool sb_screentime_probe_in_session(void);
// Change/clear auto search (no entered current passcode): when
// currentPin is NULL/empty and a passcode is set, the change/clear
// path itself finds the current passcode, then performs the
// change/clear it was asked for. This is NOT the verify-only
// action. foundPinOut (either may be NULL) receives the matched
// current passcode for explicit caller-side result display; it
// stays empty when no passcode is set or none matched. The search
// is no-count by construction (Phase 2): it first tries an offline
// PBKDF2-HMAC-SHA1 match against the legacy hash+salt when those
// exist; otherwise it locates the daemon PIN attempt counter
// (UserDefaultsPINAuthenticationAttemptsStore), resets it to zero
// and re-reads/verifies the reset BEFORE spending any verifyPIN:,
// then resets+re-verifies after every mismatch, so attempts never
// accumulate toward lockout. If the counter cannot be reset and
// verified, the search refuses to run instead of burning attempts.
// Wrong candidates are never logged; the search also stops on
// lockout / timeout / unknown daemon answers. With an entered
// currentPin the old single-check behaviour is kept and
// foundPinOut receives that PIN on success.
bool sb_screentime_change_passcode_in_session(const char *currentPin,
                                              const char *newPin,
                                              char *foundPinOut,
                                              size_t foundPinLen,
                                              char *errorOut,
                                              size_t errorOutLen);
bool sb_screentime_clear_passcode_in_session(const char *currentPin,
                                             char *foundPinOut,
                                             size_t foundPinLen,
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
// Verify one user-entered passcode against the daemon (verifyPIN:).
// Returns 1 match, 0 mismatch, -1 could not verify. resultOut gets a
// human-readable outcome incl. the daemon error (timeout surfaces
// there). Attempt count / next-attempt time are NOT returned: every
// 24A446 route to them is completion-block based
// (fetchPINAttemptStatus:, restrictionsPasscodeEntryAttemptCount...)
// or an opaque Swift XPC parameter, and remotecall cannot construct
// either; that missing part is stated in resultOut, not faked.
int sb_screentime_verify_passcode_in_session(const char *pin,
                                             char *resultOut,
                                             size_t resultOutLen);
// Read this device's own stored Screen Time passcode material for
// on-device display only. 24A446 storage (real binaries): the current
// passcode is kept as a plaintext Keychain generic password
// (service "ParentalControls", account "user", default access group
// "apple" -- SpringBoard and ScreenTimeAgent both hold it first, and
// SpringBoard links SettingsFoundation), read via
// +[SFRestrictionsPasscodeController _keychainPasswordForRestrictions];
// the legacy form is hash+salt in CFPreferences domain
// com.apple.restrictionspassword (RestrictionsPasswordKey/Salt, HMAC-
// SHA1), read via +hashForHashAndSaltLegacyRestrictions /
// +saltForHashAndSaltLegacyRestrictions and shown as hex. The stored
// value is cross-checked once with verifyPIN: so a stale legacy value
// is labelled as such. resultOut is caller memory only: this read
// never logs the value and never writes defaults; the Settings UI
// writes it to Documents/pas.txt or the Cyanide log only when the
// user explicitly taps Export and picks that destination. The legacy
// pinFromHashAndSaltLegacyPassword brute-force recovery is NOT used.
bool sb_screentime_read_stored_passcode_in_session(char *resultOut,
                                                   size_t resultOutLen);
// Activity log (2026-12-30 request; audit
// sweep/audit-screentime-activity.md). Raw usage events live in Biome
// streams / the CoreDuet knowledge store under UsageTrackingAgent;
// STUsage CoreData is a recomputed aggregate cache, not an editable
// log. Read tries three synchronous routes (UsageTrackingAgent.private
// wrapper, in-process USUsageQuerying, ScreenTimeCore data source) and
// reports each route's verdict in resultOut; SpringBoard lacks the
// private usage-tracking entitlement, so route A may be refused and
// that refusal is shown, not hidden. Web/media history deletion goes
// through STPrivateServiceClient to ScreenTimeAgent.private with a
// nil completion handler (the client wrapper nil-checks it in the
// 24A446 binary); it is irreversible and there is no re-import API.
// App-usage history deletion/rewrite has no reachable route (daemon
// reset needs a reply block plus the missing entitlement, no API
// rewrites usage numbers, Biome writer entitlement excludes AppUsage)
// and is not offered.
bool sb_screentime_activity_read_in_session(char *resultOut,
                                            size_t resultOutLen);
bool sb_screentime_activity_delete_web_history_in_session(
    char *resultOut, size_t resultOutLen);

#endif /* sb_internal_settings_h */
