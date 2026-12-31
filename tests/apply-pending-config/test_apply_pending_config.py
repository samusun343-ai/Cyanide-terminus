#!/usr/bin/env python3
"""Config edits mark apply-pending; confirmed additional value writes.

Audit: analysis/tweak-by-tweak-ipsw.md group 2/3/4. A config edit while a
tweak is enabled+applied with no SpringBoard session used to be dropped
behind the stale applied marker (LockGlyph/Mascot picker/LiveWP video).
Static only, no device needed.
"""
import pathlib
ROOT = pathlib.Path(__file__).resolve().parents[2]
S = (ROOT / "Cyanide/SettingsViewController.m").read_text()

note = S[S.index("static void settings_note_package_configuration_changed"):]
note = note[:note.index("\n}\n")]
for prefix, key in [
    ("LockGlyph", "kSettingsLockGlyphEnabled"),
    ("LiveWP", "kSettingsLiveWPEnabled"),
    ("Mascot", "kSettingsMascotEnabled"),
    ("StatBar", "kSettingsStatBarEnabled"),
    ("NSBar", "kSettingsNSBarEnabled"),
    ("NiceBarLite", "kSettingsNiceBarLiteEnabled"),
    ("SwitcherAutoClose", "kSettingsSwitcherAutoCloseEnabled"),
]:
    assert f'hasPrefix:@"{prefix}"]' in note and key in note, prefix
# GravityLite shake/slider updates are in-place/local; marking pending
# there would strand it (live branch never re-marks applied).
assert 'hasPrefix:@"GravityLite"]' not in note
# Enabled key itself never marks pending.
assert "![key isEqualToString:packageKey]" in note

# Picker/import/clear paths only schedule live apply, so scheduling a
# config key must itself note the change.
sched = S[S.index("static void settings_schedule_live_apply_for_key(NSString *key)"):]
sched = sched[:sched.index("settings_schedule_live_apply_for_key_internal(capturedKey)")]
assert "settings_note_package_configuration_changed(key);" in sched

# LiveWP import captures applied before the note clears the marker, and
# the in-session swap re-marks applied on success.
imp = S[S.index("- (void)finishLiveWPVideoImportAndSwapIfRunning"):]
imp = imp[:imp.index("\n}\n")]
assert imp.index("settings_tweak_is_applied") < imp.index(
    "settings_note_package_configuration_changed(kSettingsLiveWPVideoPath)")
assert "settings_mark_tweak_applied(kSettingsLiveWPEnabled, ok)" in imp

def tweak(name):
    return (ROOT / f"Cyanide/tweaks/{name}").read_text()

lg = tweak("lockglyph.m")
assert '"setMuted:"' in lg and '"origHidden"' in lg
assert lg.count('"setHidden:"') >= 2  # hide stock + restore on stop

m = tweak("mascot.m")
assert '"setPointOfView:"' in m and "!userModel" in m
assert '"setWindowScene:", 0' in m  # stop detaches the overlay window

w = tweak("livewp.m")
assert '"setMuted:"' in w and '"setMasksToBounds:"' in w
assert '"origAudioCategory"' in w and '"category"' in w  # save + restore

b = tweak("sbcustomizer.m")
assert "hideLabels ? 0 : 1" in b  # showsLabels written back on un-hide
assert '"SBIconLocationFolder", !hideLabels' in b
assert b.count('"setNumberOfLandscapeColumns:"') >= 2  # grid + dock

# --- Explicit queueing (overnight-queue-plan.md section 2c) ---
# A config edit queues its package explicitly (Confirm applies it with no
# session); the queue method itself posts change-only, never enqueue, so a
# settings edit cannot start a right-away run.
assert "queuePackageForApplyWithEnabledKey:packageKey" in note
assert note.index("settings_mark_tweak_applied(packageKey, NO)") < \
    note.index("queuePackageForApplyWithEnabledKey:packageKey")
# FloatingDock App Library / Recents edits queue the iPad Dock package.
assert 'hasPrefix:@"FloatingDock"]' in note
assert "kSettingsFloatingDockEnabled" in note
# SBC: guarded on SBC enabled, for both the mark and the queue, so a config
# edit while disabled cannot queue an activation.
sbc = note[note.index("settings_key_is_sbc_configuration(key)"):]
assert "boolForKey:kSettingsSBCEnabled" in sbc
assert sbc.index("boolForKey:kSettingsSBCEnabled") < \
    sbc.index("queuePackageForApplyWithEnabledKey:kSettingsSBCEnabled")
assert sbc.index("boolForKey:kSettingsSBCEnabled") < \
    sbc.index("settings_mark_tweak_applied(kSettingsSBCEnabled, NO)")

Q = (ROOT / "Cyanide/installer/PackageQueue.m").read_text()
queue_edit = Q[Q.index("- (BOOL)queuePackageForApplyWithEnabledKey:"):]
queue_edit = queue_edit[:queue_edit.index("\n}\n")]
assert "notifyChange" in queue_edit and "notifyEnqueue" not in queue_edit

# Live-apply / run success dequeues the explicit entry at the single
# mark-applied choke point, only on applied=YES.
mark = S[S.index("static void settings_mark_tweak_applied(NSString *key, BOOL applied)\n{"):]
mark = mark[:mark.index("\n}\n")]
assert "if (applied)" in mark
assert "dequeueExplicitInstallWithEnabledKey:key" in mark
assert mark.index("if (applied)") < \
    mark.index("dequeueExplicitInstallWithEnabledKey:key")

# FloatingDock rows: own keys, registered defaults YES (preserve the
# forced-on App Library / Recents behaviour), toggle rows, and the
# live-apply key set covers them (only the enabled key stops the Dock).
assert 'kSettingsFloatingDockAppLibrary = @"FloatingDockAppLibrary"' in S
assert 'kSettingsFloatingDockRecents = @"FloatingDockRecents"' in S
assert "kSettingsFloatingDockAppLibrary: @YES" in S
assert "kSettingsFloatingDockRecents: @YES" in S
rows = S[S.index("- (NSArray<NSDictionary *> *)floatingDockRows"):]
rows = rows[:rows.index("\n}\n")]
assert rows.count('@"kind": @"toggle"') == 2
assert "kSettingsFloatingDockAppLibrary" in rows
assert "kSettingsFloatingDockRecents" in rows
fdkey = S[S.index("static BOOL settings_key_is_floatingdock"):]
fdkey = fdkey[:fdkey.index("\n}\n")]
assert "kSettingsFloatingDockAppLibrary" in fdkey
assert "kSettingsFloatingDockRecents" in fdkey

print("apply-pending config ok")
