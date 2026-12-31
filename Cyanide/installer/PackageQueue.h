//
//  PackageQueue.h
//  Cyanide
//
//  Sileo-style install/uninstall queue. User taps Install/Uninstall in a
//  package detail page; nothing applies until commit() is called from the
//  Queue review screen.
//

#import <Foundation/Foundation.h>
#import "Package.h"

NS_ASSUME_NONNULL_BEGIN

extern NSString * const PackageQueueDidChangeNotification;
// Posted after a package was added to the queue: the Installer may apply it
// right away instead (see -rightAwayKeys).
extern NSString * const PackageQueueDidEnqueueNotification;

// Intent stored per package once enqueued.
typedef NS_ENUM(NSInteger, PackageQueueIntent) {
    PackageQueueIntentNone = 0,
    PackageQueueIntentInstall,
    PackageQueueIntentUninstall,
};

@interface PackageQueue : NSObject

+ (instancetype)sharedQueue;

// Explicit installs the user queued (Install/Activate, a config edit, or
// swiping a needs-apply row to queue it). These are what -commit applies.
@property (nonatomic, readonly) NSArray<Package *> *explicitQueuedInstalls;
// Enabled tweaks that need applying again (respring/restart dropped the
// applied marker, a failed apply, a settings change) but that the user has
// not queued. Display/re-apply only: -commit never sweeps these in, and
// removing/clearing the queue never deactivates them.
@property (nonatomic, readonly) NSArray<Package *> *autoQueuedInstalls;
// Union of explicit + auto installs. Visibility only (popup bar / queue
// entry points); use the explicit/auto split for counts and copy.
@property (nonatomic, readonly) NSArray<Package *> *queuedInstalls;
@property (nonatomic, readonly) NSArray<Package *> *queuedUninstalls;
// Union count (explicit installs + auto installs + uninstalls). Visibility
// only; Confirm/Clear must use -explicitPendingCount.
@property (nonatomic, readonly) NSInteger pendingCount;
// Explicit installs + uninstalls: the changes -commit would apply.
@property (nonatomic, readonly) NSInteger explicitPendingCount;

// Explicit intent only: an auto (needs-apply) package has intent None.
- (PackageQueueIntent)intentForPackage:(Package *)package;
- (BOOL)canQueueIntent:(PackageQueueIntent)intent
            forPackage:(Package *)package
                reason:(NSString * _Nullable * _Nullable)reason;

// Sileo-style "tap toggles queue":
//   not installed + not queued  → queue install
//   not installed + queued      → cancel queue
//   installed     + not queued  → queue uninstall
//   installed     + queued      → cancel queue
- (void)toggleForPackage:(Package *)package;

- (void)queueIntent:(PackageQueueIntent)intent forPackage:(Package *)package;
// Removes explicit queue entries only; never deactivates an enabled tweak
// that merely needs applying again.
- (void)removePackage:(Package *)package;
// Clears explicit installs/uninstalls only; auto (needs-apply) tweaks stay
// enabled.
- (void)clear;

// Config-edit path: explicitly queue the toggle tweak with this enabledKey
// for apply, so Confirm applies it (scoped to that key) when no live apply
// happened. Posts the change notification only, never the enqueue one, so a
// settings edit cannot start a right-away run by itself. Returns NO when
// already queued, when a deactivation for it is queued, when the key is
// repo-driven, or when no queueable toggle package has that key.
- (BOOL)queuePackageForApplyWithEnabledKey:(NSString *)enabledKey;
// Drops the explicit install with this enabledKey, if any (live apply
// already applied the config edit, so its Confirm row is redundant).
- (void)dequeueExplicitInstallWithEnabledKey:(NSString *)enabledKey;

// YES from -commit until the run it hands off to finishes (bounded by a
// 10-minute handoff timeout in case that run never reports completion).
@property (nonatomic, readonly) BOOL isCommitting;

// Writes the persisted state for every explicitly queued package (not
// enabled tweaks that only need applying again), then runs pending actions
// scoped to just those packages. Clears the explicit queue afterwards.
// Returns NO (and does nothing) when a commit is already running.
- (BOOL)commit;

// Right-away variant of -commit: same explicit-only scope, but refuses
// (NO) unless every queued package is a plain toggle tweak.
- (BOOL)commitOnlyQueuedPackages;

// Commits and runs just this toggle tweak; everything else stays queued. Turns
// it off when that is what's queued for it, otherwise applies it (again).
- (BOOL)commitOnlyPackage:(Package *)package;

// Queues an enabled toggle tweak that waits to be applied again explicitly,
// so "Apply Installer changes right away" applies it by itself.
- (void)applyPackageNow:(Package *)package;

// Enabling keys of the queued packages when every one of them is a plain
// toggle tweak (what "Apply Installer changes right away" handles); nil
// otherwise or when nothing is queued.
- (nullable NSSet<NSString *> *)rightAwayKeys;

@end

NS_ASSUME_NONNULL_END
