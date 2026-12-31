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

print("apply-pending config ok")
