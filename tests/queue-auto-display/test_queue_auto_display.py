#!/usr/bin/env python3
"""Auto (needs-apply) tweaks are displayed honestly, not as queued changes.

Explicit installs/uninstalls are what Confirm applies; enabled tweaks that
need applying again (respring/restart/settings change) show as needs-apply,
never count toward Confirm/Clear, and are never deactivated by
Remove/Clear/Cancel. A config edit queues explicitly via
-queuePackageForApplyWithEnabledKey: (change notification only, so it cannot
start a right-away run) and live-apply success dequeues it.

Static checks run anywhere; the extracted-ObjC behaviour checks need
xcrun/clang + Foundation (macOS CI), like tests/queue-apply-one.
"""
import pathlib, shutil, subprocess, tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
D = ROOT / "Cyanide/installer"
H = (D / "PackageQueue.h").read_text()
Q = (D / "PackageQueue.m").read_text()
REVIEW = (D / "QueueReviewViewController.m").read_text()
POPUP = (D / "QueuePopupBar.m").read_text()
CATEGORY = (D / "CategoryPackagesViewController.m").read_text()
DETAIL = (D / "PackageDetailViewController.m").read_text()


def method(src, sig):
    i = src.index(sig + "\n{")
    return src[i:src.index("\n}\n", i) + 3]


# --- PackageQueue API -------------------------------------------------------
for decl in ("explicitQueuedInstalls", "autoQueuedInstalls",
             "explicitPendingCount",
             "- (BOOL)queuePackageForApplyWithEnabledKey:",
             "- (void)dequeueExplicitInstallWithEnabledKey:"):
    assert decl in H, decl
# Union semantics preserved for visibility consumers (popup entry,
# InstallProgress keeps-queue-open, MainTabBar insets).
assert "queuedInstalls" in H and "pendingCount" in H

intent = method(Q, "- (PackageQueueIntent)intentForPackage:(Package *)package")
assert "PackageShouldAutoQueueForApply" not in intent  # intent is explicit-only
for sig in ("- (void)removePackage:(Package *)package", "- (void)clear"):
    assert "applyCommittedState" not in method(Q, sig), sig  # never deactivates
queue_edit = method(Q, "- (BOOL)queuePackageForApplyWithEnabledKey:(NSString *)enabledKey")
assert "[self notifyChange]" in queue_edit
assert "notifyEnqueue" not in queue_edit  # settings edits never start a run
assert "PackageEnabledKeyIsRepoDriven" in queue_edit
dequeue = method(Q, "- (void)dequeueExplicitInstallWithEnabledKey:(NSString *)enabledKey")
assert "[self notifyChange]" in dequeue
assert "for (Package *p in self.installs)" in method(
    Q, "- (BOOL)hasQueuedRepoTweakInstallExcludingPackage:(Package *)package")

# --- Queue Review -----------------------------------------------------------
assert "q.queuedInstalls" not in REVIEW
assert ".pendingCount" not in REVIEW
assert "return q.explicitQueuedInstalls;" in method(
    REVIEW, "- (NSArray<Package *> *)packagesForSection:(NSInteger)section")
for sig in ("- (void)refreshUI", "- (void)didTapConfirm", "- (void)didTapClear"):
    assert "explicitPendingCount" in method(REVIEW, sig), sig
assert "Confirming re-runs" not in REVIEW
assert "Confirm does not re-apply these" in REVIEW
assert "Enabled; needs apply" in REVIEW
assert "stay enabled" in method(REVIEW, "- (void)didTapClear")
leading = method(
    REVIEW,
    "- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView\n"
    "    leadingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath")
assert "autoQueuedInstalls" in leading  # only needs-apply rows can be queued
assert "queueIntent:PackageQueueIntentInstall" in leading
assert "QueueReviewSectionReApply" in leading

# --- Popup bar --------------------------------------------------------------
assert "queuedInstalls" not in POPUP.replace("explicitQueuedInstalls", "") \
    .replace("autoQueuedInstalls", "")
assert ".pendingCount" not in POPUP
assert "autoQueuedInstalls" in POPUP and "explicitQueuedInstalls" in POPUP
assert "need re-apply" in POPUP and "Tap to review" in POPUP

# --- Packages list / detail -------------------------------------------------
assert '"NEEDS APPLY"' in CATEGORY and "isQueuedForApply" in CATEGORY
assert "Enabled; Needs Apply" in DETAIL
can_apply = method(DETAIL, "- (BOOL)canApplyNow")
assert "!= PackageQueueIntentInstall" not in can_apply  # auto rows qualify
assert "isQueuedForApply" in can_apply
apply_menu = method(DETAIL, "- (UIMenu *)applyNowMenu")
assert "queueIntent:PackageQueueIntentUninstall" in apply_menu
assert "removePackage" not in apply_menu  # Deactivate queues, not dequeues

# --- Behaviour (extracted ObjC, macOS only) ---------------------------------
# Extraction runs everywhere so a renamed method fails the static pass too.
CODE = "".join(method(Q, sig) for sig in (
    "- (NSArray<Package *> *)explicitQueuedInstalls",
    "- (NSArray<Package *> *)autoQueuedInstalls",
    "- (NSArray<Package *> *)queuedInstalls",
    "- (NSArray<Package *> *)queuedUninstalls",
    "- (PackageQueueIntent)intentForPackage:(Package *)package",
    "- (Package *)packageInArray:(NSArray<Package *> *)array matching:(Package *)package",
    "- (BOOL)hasQueuedRepoTweakInstallExcludingPackage:(Package *)package",
    "- (void)removePackage:(Package *)package",
    "- (void)clear",
    "- (BOOL)queuePackageForApplyWithEnabledKey:(NSString *)enabledKey",
    "- (void)dequeueExplicitInstallWithEnabledKey:(NSString *)enabledKey",
    "- (BOOL)commitOnlyPackage:(Package *)package",
))
CODE += "\n".join(line for line in Q.splitlines()
                  if line.startswith(("- (NSInteger)pendingCount",
                                      "- (NSInteger)explicitPendingCount"))) + "\n"
assert CODE.count("- (NSInteger)pendingCount") == 1
assert CODE.count("- (NSInteger)explicitPendingCount") == 1

if not shutil.which("xcrun"):
    print("queue auto display ok (static only; xcrun unavailable)")
    raise SystemExit(0)

STUB = r'''
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include <assert.h>
typedef enum { PackageInstallKindToggle, PackageInstallKindRepoTweak,
               PackageInstallKindDirectTool } PackageInstallKind;
typedef enum { PackageQueueIntentNone, PackageQueueIntentInstall,
               PackageQueueIntentUninstall } PackageQueueIntent;
static NSString * const kSettingsQuickLoaderEnabled = @"ql-key";
static BOOL running; BOOL settings_run_in_flight(void) { return running; }
@interface Package : NSObject
@property PackageInstallKind kind;
@property (copy) NSString *identifier, *enabledKey;
@property BOOL isInstalled, isQueuedForApply, isInstallDisabled;
@property BOOL repoTweakUsesQuickLoader, cannotQueue, on;
@end
@implementation Package
- (BOOL)applyCommittedState:(BOOL)s { self.on = s; return YES; }
@end
static NSArray *catalog;
@interface PackageCatalog : NSObject + (NSArray *)allPackages; @end
@implementation PackageCatalog
+ (NSArray *)allPackages { return catalog ?: @[]; }
@end
static NSSet *repoDrivenKeys;
static BOOL PackageEnabledKeyIsRepoDriven(NSString *k) {
    return k.length && [repoDrivenKeys containsObject:k];
}
static BOOL PackageCanQueueInstall(Package *p) {
    return p.kind != PackageInstallKindDirectTool && !p.cannotQueue;
}
static BOOL PackageShouldAutoQueueForApply(Package *p) {
    if (p.kind == PackageInstallKindRepoTweak) return NO;
    if (p.kind == PackageInstallKindToggle &&
        PackageEnabledKeyIsRepoDriven(p.enabledKey)) return NO;
    return p.isQueuedForApply;
}
static Package *pkg(NSString *i, NSString *k) {
    Package *p = [Package new]; p.identifier = i; p.enabledKey = k; return p;
}
@interface Queue : NSObject
@property (strong) NSMutableArray *installs, *uninstalls;
@property NSInteger changeCount, enqueueCount;
@property BOOL isCommitting, awaitingRunCompletion;
@property (copy) NSSet *runOnlyKeys, *ran;
@property (readonly) NSArray *explicitQueuedInstalls, *autoQueuedInstalls;
@property (readonly) NSArray *queuedInstalls, *queuedUninstalls;
@property (readonly) NSInteger pendingCount, explicitPendingCount;
@end
@implementation Queue
- (void)notifyChange { self.changeCount++; }
- (void)notifyEnqueue { self.enqueueCount++; }
- (void)finishCommitRunningActions:(BOOL)r allApplied:(BOOL)a {
    assert(r && a); self.ran = self.runOnlyKeys; self.runOnlyKeys = nil;
}
'''
MAIN = r'''
@end
int main(void) { @autoreleasepool {
    Package *a = pkg(@"a", @"a-key");                                  // explicit
    Package *b = pkg(@"b", @"b-key"); b.isInstalled = b.isQueuedForApply = b.on = YES;
    Package *c = pkg(@"c", @"c-key"); c.isInstalled = c.isQueuedForApply = c.on = YES;
    Package *d = pkg(@"d", @"d-key"); d.isInstalled = d.on = YES;      // applied
    Package *e = pkg(@"e", @"e-key"); e.kind = PackageInstallKindRepoTweak;
    e.isInstalled = e.isQueuedForApply = e.on = YES;                   // repo: no auto
    Package *f = pkg(@"f", @"f-key"); f.isInstalled = f.isQueuedForApply = f.on = YES;
    Package *ql = pkg(@"ql", @"ql-key");
    ql.isInstalled = ql.isQueuedForApply = ql.on = YES;
    catalog = @[a, b, c, d, e, f, ql];
    repoDrivenKeys = [NSSet setWithObject:@"f-key"];                   // f: repo-driven

    Queue *q = [Queue new];
    q.installs = [@[a] mutableCopy]; q.uninstalls = [@[c] mutableCopy];
    assert([q.explicitQueuedInstalls isEqual:@[a]]);
    assert(([q.autoQueuedInstalls isEqual:@[b, ql]]));   // c excluded: uninstall queued
    assert(([q.queuedInstalls isEqual:@[a, b, ql]]));    // union unchanged
    assert(q.explicitPendingCount == 2 && q.pendingCount == 4);
    assert([q intentForPackage:b] == PackageQueueIntentNone);       // auto != queued
    assert([q intentForPackage:a] == PackageQueueIntentInstall);
    assert([q intentForPackage:c] == PackageQueueIntentUninstall);

    [q removePackage:b];                                  // remove never deactivates
    assert(b.on && [q.explicitQueuedInstalls isEqual:@[a]]);
    [q clear];                                            // clear never deactivates
    assert(b.on && c.on && q.explicitPendingCount == 0);
    assert(([q.autoQueuedInstalls isEqual:@[b, c, ql]]));
    assert(q.pendingCount == 3);

    // Config-edit explicit queueing.
    NSInteger changes = q.changeCount;
    assert([q queuePackageForApplyWithEnabledKey:@"b-key"]);
    assert([q.explicitQueuedInstalls isEqual:@[b]]);
    assert(q.changeCount == changes + 1 && q.enqueueCount == 0);  // no right-away
    assert(![q queuePackageForApplyWithEnabledKey:@"b-key"]);     // dedupe
    assert(q.changeCount == changes + 1);
    q.uninstalls = [@[c] mutableCopy];
    assert(![q queuePackageForApplyWithEnabledKey:@"c-key"]);     // keep deactivation
    assert([q.queuedUninstalls isEqual:@[c]]);
    q.uninstalls = [NSMutableArray array];
    assert(![q queuePackageForApplyWithEnabledKey:@"f-key"]);     // repo-driven
    Package *g = pkg(@"g", @"g-key");
    g.isInstalled = g.isQueuedForApply = g.isInstallDisabled = YES;
    Package *h = pkg(@"h", @"h-key");
    h.isInstalled = h.isQueuedForApply = h.cannotQueue = YES;
    catalog = [catalog arrayByAddingObjectsFromArray:@[g, h]];
    assert(![q queuePackageForApplyWithEnabledKey:@"g-key"]);     // disabled
    assert(![q queuePackageForApplyWithEnabledKey:@"h-key"]);     // cannot queue
    assert(![q queuePackageForApplyWithEnabledKey:@"e-key"]);     // repo, not toggle
    assert(![q queuePackageForApplyWithEnabledKey:@"nope"]);
    assert(![q queuePackageForApplyWithEnabledKey:@""]);
    assert(![q queuePackageForApplyWithEnabledKey:nil]);
    assert([q.explicitQueuedInstalls isEqual:@[b]] && q.enqueueCount == 0);

    // Live-apply success dequeues only the matching explicit install.
    changes = q.changeCount;
    [q dequeueExplicitInstallWithEnabledKey:@"nope"];
    assert(q.changeCount == changes);
    [q dequeueExplicitInstallWithEnabledKey:@"b-key"];
    assert(q.explicitQueuedInstalls.count == 0 && q.changeCount == changes + 1);
    [q dequeueExplicitInstallWithEnabledKey:@"b-key"];
    assert(q.changeCount == changes + 1);

    // Play-button path: applying an auto row alone leaves the queue intact.
    q.installs = [@[a] mutableCopy];
    assert([q commitOnlyPackage:b] && b.on);
    assert([q.ran isEqual:[NSSet setWithObject:@"b-key"]]);
    assert([q.explicitQueuedInstalls isEqual:@[a]]);
    q.isCommitting = NO;

    // QuickLoader filtering stays in the auto half / union.
    Package *r = pkg(@"r", nil); r.kind = PackageInstallKindRepoTweak;
    r.repoTweakUsesQuickLoader = YES;
    q.installs = [@[r] mutableCopy];
    assert(([q.autoQueuedInstalls isEqual:@[b, c]]));    // native QL filtered out
    assert(([q.queuedInstalls isEqual:@[r, b, c]]));
    assert([q hasQueuedRepoTweakInstallExcludingPackage:a]);
    assert(![q hasQueuedRepoTweakInstallExcludingPackage:r]);
    q.installs = [@[r, ql] mutableCopy];
    assert(([q.explicitQueuedInstalls isEqual:@[r, ql]]));
    assert(![q.queuedInstalls containsObject:ql]);        // union as before
} }
'''
with tempfile.TemporaryDirectory() as t:
    t = pathlib.Path(t)
    (t / "m.m").write_text(STUB + CODE + MAIN)
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-Wno-everything",
                    "-framework", "Foundation", t / "m.m", "-o", t / "t"],
                   check=True)
    subprocess.run([t / "t"], check=True)
print("queue auto display ok")
