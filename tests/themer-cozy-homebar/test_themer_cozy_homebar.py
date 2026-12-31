#!/usr/bin/env python3
"""Themer package/enable, CozyBadges settings rows, Hide Home Bar restore.

Audit: analysis/tweak-by-tweak-ipsw.md group 3. Themer had no Installer
package and ThemerEnabled was force-cleared at launch (unreachable
standalone); CozyBadges manual RGB / singular / plural / per-app text had
no settings rows; hide_home_bar restore was a no-op that claimed success
while the zeroed asset page survives respring. Static only, no device.
"""
import pathlib
ROOT = pathlib.Path(__file__).resolve().parents[2]
S = (ROOT / "Cyanide/SettingsViewController.m").read_text()
CAT = (ROOT / "Cyanide/installer/PackageCatalog.m").read_text()
Q = (ROOT / "Cyanide/installer/PackageQueue.m").read_text()
HB = (ROOT / "Cyanide/tweaks/hide_home_bar.m").read_text()
FILE_M = (ROOT / "Cyanide/utils/file.m").read_text()
FILE_H = (ROOT / "Cyanide/utils/file.h").read_text()

# 1. Themer is a queued toggle package with its Settings section.
i = CAT.index('initWithIdentifier:@"com.darksword.themer"')
pkg = CAT[i:CAT.index("Package *snowboardLite", i)]
assert "PackageInstallKindToggle" in pkg
assert "enabledKey:kSettingsThemerEnabled" in pkg
assert "themer.settingsSection = kSecThemer;" in pkg
assert "static const NSInteger kSecThemer" in CAT and "SectionThemer" in CAT
assert "\n            themer,\n" in CAT  # in the catalog list
# Queue/detail theme-selection gate already keyed on this identifier.
assert 'PackageIsThemer' in Q and "settings_themer_has_selected_theme" in Q

# 2. Launch no longer force-disables Themer; only a missing theme does
#    (mirrors SnowBoard Lite), so the package state persists.
assert ("[defaults boolForKey:kSettingsThemerEnabled] &&\n"
        "        !settings_themer_has_selected_theme()") in S
# Theme selection reachable from Settings bundles.
assert '@"section": @(SectionThemer)' in S
# Config edits mark the package apply-pending.
note = S[S.index("static void settings_note_package_configuration_changed"):]
note = note[:note.index("\n}\n")]
assert 'hasPrefix:@"Themer"]' in note and "kSettingsThemerEnabled" in note

# 3. Themer/SnowBoard Lite mutual exclusion (shared engine + stop).
assert "PackageThemeEngineConflictReason" in Q
can = Q[Q.index("- (BOOL)canQueueIntent"):]
can = can[:can.index("\n- (void)toggleForPackage")]
assert "PackageThemeEngineConflictReason(package, self.installs, self.uninstalls)" in can
assert "queuedUninstall" in Q  # same-commit swap stays possible

# 4. Clearing a theme while applied keeps disabled+applied so the next
#    run's cleanup unthems instead of stranding themed icons.
for fn, key in [("- (void)clearSelectedTheme", "kSettingsThemerEnabled"),
                ("- (void)clearSnowBoardLiteTheme",
                 "kSettingsSnowBoardLiteEnabled")]:
    body = S[S.index(fn):]
    body = body[:body.index("\n}\n")]
    assert "wasApplied" in body and key in body, fn

# 5. CozyBadges manual RGBA + singular/plural + per-app rows, defaults
#    preserving the old hardcoded red background / white text.
for key, default in [
    ("kSettingsCozyBadgesBgRed", "@255"), ("kSettingsCozyBadgesBgGreen", "@0"),
    ("kSettingsCozyBadgesBgBlue", "@0"), ("kSettingsCozyBadgesBgAlphaPct", "@100"),
    ("kSettingsCozyBadgesTextRed", "@255"), ("kSettingsCozyBadgesTextGreen", "@255"),
    ("kSettingsCozyBadgesTextBlue", "@255"), ("kSettingsCozyBadgesTextAlphaPct", "@100"),
]:
    assert f"{key}: {default}," in S, key
    assert f'@"key": {key}' in S, key  # a settings row
rows = S[S.index("- (NSArray<NSDictionary *> *)cozyBadgesRows"):]
rows = rows[:rows.index("\n}\n")]
for key in ("kSettingsCozyBadgesSingular", "kSettingsCozyBadgesPlural",
            "kSettingsCozyBadgesPerAppText"):
    assert f'@"kind": @"text", @"key": {key}' in rows, key
assert rows.count('@"kind": @"slider"') == 10  # 8 manual color + radius + font
# Config reads the keys (no hardcoded manual colors left) and parses per-app.
cfg = S[S.index("static CozyBadgesConfig settings_cozybadges_config_from_defaults"):]
cfg = cfg[:cfg.index("\n}\n")]
for field in ("backgroundRed", "backgroundGreen", "backgroundBlue",
              "backgroundAlpha", "textRed", "textGreen", "textBlue",
              "textAlpha", "perAppText"):
    assert f"config.{field} =" in cfg, field
assert "config.backgroundRed = 1.0" not in cfg
assert "settings_cozybadges_per_app_text" in S
assert 'componentsSeparatedByString:@";"' in S
assert 'componentsSeparatedByString:@"|"' in S
# Any CozyBadges* key already notes apply-pending + live-applies.
assert 'hasPrefix:@"CozyBadges"]' in note

# 6. Hide Home Bar: backup before zero, write-back restore, honest
#    failure without a same-boot backup.
assert "hide_home_bar_capture_backup" in HB
assert HB.index("hide_home_bar_capture_backup();") < HB.index(
    "zero_system_file_page(")
assert "write_system_file_page(" in HB
assert "hide_home_bar_has_restorable_backup" in HB
assert "reboot to restore" in HB
# Backup validated against boot + file/page size; stale backup discarded.
for token in ('meta[@"boot"]', 'meta[@"fileSize"]', 'meta[@"pageSize"]',
              "hide_home_bar_discard_backup"):
    assert token in HB, token
# Restore no longer unconditionally claims success.
restore = HB[HB.index("bool hide_home_bar_restore(void)"):]
assert "return false;" in restore and "return true;" in restore
# Settings refuses restore without backup before touching registration,
# and ensures kernel access for the write-back like apply does.
apply_fn = S[S.index("BOOL settings_apply_hide_home_bar_hidden"):]
apply_fn = apply_fn[:apply_fn.index("\n}\n")]
assert apply_fn.index("hide_home_bar_has_restorable_backup") < apply_fn.index(
    "settings_set_hide_home_bar_registered_hidden(d, NO, YES)")
assert apply_fn.count("settings_ensure_kexploit") >= 1
# Write-back primitive is the generalized zero path with readback verify.
assert "write_system_file_page" in FILE_H
assert "memcpy(mapped, bytes, zerolen)" in FILE_M
assert "memcmp(verify, bytes, zerolen)" in FILE_M
zero = FILE_M[FILE_M.index("int zero_system_file_page"):]
assert "write_system_file_page(path, pageoff, zeros, page_sz)" in zero

print("themer cozy homebar ok")
