#!/usr/bin/env python3
"""Static checks: overnight-remaining A5 + A7.

A5 cozybadges: stop restores the accessory view's captured hidden
state instead of unconditionally unhiding it; pill gets
autoresizingMask + accessibility label.
A7 passcode_theme: apply/restore (and the applied-state check) cover
every existing TelephonyUI-<n> folder, not only the first holding
digits. Confirmed names / pure file logic only.
"""
import pathlib

ROOT = pathlib.Path(__file__).resolve().parents[2]
T = ROOT / "Cyanide/tweaks"
COZY = (T / "cozybadges.m").read_text()
COZY_H = (T / "cozybadges.h").read_text()
PT = (T / "passcode_theme.m").read_text()
PT_H = (T / "passcode_theme.h").read_text()


def segment(src, start, end):
    i = src.index(start)
    return src[i:src.index(end, i)]


# --- A5: capture original accessory hidden state on apply ---
apply_ = segment(COZY, "bool cozybadges_apply_in_session",
                 "bool cozybadges_refresh_in_session")
assert '"accessoryView"' in apply_ and '"isHidden"' in apply_
# captured before the badge suppression that may hide it
assert apply_.index("origAccessoryHidden") \
    < apply_.index('"setIconAccessoryAlpha:"')
# -1 sentinel for "no accessory at apply: nothing to undo"
assert "double origAccessoryHidden = -1.0;" in apply_
assert "cb_number_double(origAccessoryHidden)" in apply_
# published in state and in the rollback state, released on all paths
assert COZY.count('"origAccessoryHidden"') == 3  # stop read + 2 dict sets
assert 'cb_dict_set(state, "origAccessoryHidden", accessoryHiddenArray)' \
    in apply_
assert 'cb_dict_set(rollback, "origAccessoryHidden",' in apply_
assert apply_.count("accessoryHiddenArray, \"release\"") == 3

# --- A5: stop restores captured state, never a blanket unhide ---
stop = segment(COZY, "static bool cb_stop_locked",
               "bool cozybadges_stop_in_session")
assert 'cb_dict_get(state, "origAccessoryHidden")' in stop
assert "hidden > 0.5 ? 1 : 0" in stop
assert "hidden >= 0" in stop  # sentinel / legacy state touches nothing
# the old unconditional unhide is gone
assert 'r_msg2_main(accessory, "setHidden:", 0, 0, 0, 0)' not in COZY
# SpringBoard refresh still runs after the restore
assert stop.index('"setHidden:"') < stop.index('"_updateAccessoryViewAnimated:"')
assert "accessory hidden state" in COZY_H

# --- A5: pill autoresizing + accessibility label ---
assert '"setAutoresizingMask:"' in apply_
assert "(1 | 4 | 8 | 32)" in apply_  # flexible L/R/T/B margins, fixed size
assert 'r_responds(pill, "setAutoresizingMask:")' in apply_
assert '"setAccessibilityLabel:"' in apply_
assert 'r_responds(pill, "setAccessibilityLabel:")' in apply_
# label carries the pill text, set before the retained string is released
assert apply_.index('"setAccessibilityLabel:"') \
    < apply_.index('r_msg2(textStr, "release"')

# --- A7: all-folders target merge ---
merge = segment(PT, "pt_existing_telephony_base_paths",
                "pt_compute_current_images")
assert "pt_telephony_cache_candidates()" in merge
assert "fileExistsAtPath:path isDirectory:&isDir" in merge
# every existing folder is scanned; empty folders contribute nothing
assert "for (NSString *basePath in existing)" in merge
assert "pt_scan_targets(basePath)" in merge
assert "if (targets.count == 0) continue;" in merge
# paths deduped across folders; contributing folders reported
assert "![paths containsObject:path]" in merge
assert "contributingOut" in merge and "existingCountOut" in merge
# explicit restore base is an extra folder, not a narrowing limit
assert "![candidates containsObject:extraPath]" in merge

apply_pt = segment(PT, "bool settings_passcode_apply_digits",
                   "bool settings_passcode_restore_originals")
assert "pt_all_targets_by_digit(nil, &basePaths, &existingFolders)" in apply_pt
# no longer resolves/writes only the first folder with digits
assert "settings_passcode_telephony_base_path()" not in apply_pt
assert "settings_passcode_targets_by_digit(basePath)" not in apply_pt
assert "pt_targets_file_count(targets)" in apply_pt
assert "pt_folder_names(basePaths)" in apply_pt
# no-cache vs empty-cache errors stay distinct
assert "existingFolders == 0" in apply_pt
assert "targets.count == 0" in apply_pt
# snapshot/backup/rollback machinery now spans the merged paths
assert "pt_snapshot_and_back_up_targets(plannedPaths, plannedArt)" in apply_pt
assert "pt_rollback_snapshots(snapshots, lockedDirs)" in apply_pt

restore_pt = segment(PT, "bool settings_passcode_restore_originals",
                     "#pragma mark - Theme library")
assert "pt_all_targets_by_digit(basePath, &basePaths, &existingFolders)" \
    in restore_pt
assert "settings_passcode_telephony_base_path()" not in restore_pt
assert "settings_passcode_targets_by_digit(basePath)" not in restore_pt
# per-path backups: folders without a backup for a file are skipped
assert "pt_backup_path(path)" in restore_pt
assert "existingFolders == 0" in restore_pt

# applied-state check covers every folder's file for the digit
state = segment(PT, "pt_compute_style_state",
                "PTPasscodeStyleState settings_passcode_style_state")
assert "pt_all_targets_by_digit(nil, NULL, NULL)" in state
assert "for (NSString *path in paths)" in state
assert "paths.firstObject" not in state
assert "PTPasscodeStyleStateNotApplied" in state

assert "every existing" in PT_H and "TelephonyUI-<n>" in PT_H

print("cozybadges accessory-hidden + passcode all-folders checks passed")
