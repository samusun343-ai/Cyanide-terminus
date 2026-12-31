#!/usr/bin/env python3
"""Axon/stagestrip settings wiring + 24A446 dead-name cleanup (remaining A2/A3/A4).

Static checks only. Dead-name rule applied here: a name confirmed absent
from the 24A446 shared cache is deleted when a confirmed primary route
survives (or it was never called/used). Three 24A446-dead names are
legacy-primary on pre-27 -- the only OS where their tweaks run -- and
are asserted KEPT with their reason, pending a min-OS decision
(remaining C5): NCNotificationCombinedListViewController (axon),
SBUIController (sb_materials backdrop), SBSceneManagerCoordinator /
mainDisplaySceneManager (stagestrip).
"""
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[2]
CY = ROOT / "Cyanide"


def read(rel):
    return (CY / rel).read_text()


CAT = read("installer/PackageCatalog.m")
SET = read("SettingsViewController.m")
SETH = read("SettingsViewController.h")
AVAIL = read("ios27_availability.m")

# --- Axon wiring: package -> SectionAxonLite, rows no longer empty.
assert "static const NSInteger kSecAxonLite         = SectionAxonLite;" in CAT
assert "axon.settingsSection = kSecAxonLite;" in CAT
axon_rows = SET[SET.index("- (NSArray<NSDictionary *> *)axonLiteRows"):]
axon_rows = axon_rows[:axon_rows.index("\n}\n")]
assert "return @[];" not in axon_rows
assert '@"kind": @"info"' in axon_rows
assert "ios27_unavailable_key(kSettingsAxonLiteEnabled)" in axon_rows
assert "settings_tweak_is_applied(kSettingsAxonLiteEnabled)" in axon_rows
# Info rows also un-filter the Settings bundle (zero rows were filtered).
assert "if ([self rowsForSection:sec].count > 0)" in SET
assert '@"section": @(SectionAxonLite)' in SET
assert "case SectionAxonLite:  return self.axonLiteRows;" in SET
assert "section == SectionAxonLite" in SET  # settings summary

# --- Stagestrip wiring: new section appended (indices preserved), package
# points at it, rows/bundle/footer/summary/availability all wired.
enum = SETH[SETH.index("typedef NS_ENUM(NSInteger, SettingsSection)"):]
enum = enum[:enum.index("};")]
names = re.findall(r"^\s+(Section\w+)(?: = \d+)?,", enum, re.M)
assert names[-2:] == ["SectionStageStrip", "SectionCount"], names[-3:]
assert names.index("SectionNetwork") == len(names) - 3
assert "static const NSInteger kSecStageStrip       = SectionStageStrip;" in CAT
assert "stageStrip.settingsSection = kSecStageStrip;" in CAT
# Assignment stays inside the experimental compile gate with its package.
gate = CAT.index("Package *stageStrip =")
assert CAT.index("stageStrip.settingsSection", gate) < CAT.index("#endif", gate)
assert "case SectionStageStrip: return self.stageStripRows;" in SET
assert "- (NSArray<NSDictionary *> *)stageStripRows" in SET
assert '@"title": @"Dynamic Stage Lite"' in SET
assert '@"section": @(SectionStageStrip)' in SET
assert "if (s == SectionStageStrip)" in SET
assert "section == SectionStageStrip" in SET
assert "case SectionStageStrip:      return ios27_unavailable_key(kSettingsStageStripEnabled);" in AVAIL

# --- Every static package with a settings page sets settingsSection:
# axon/stagestrip were the two missing; guard the pair explicitly.
for var in ("axon", "stageStrip"):
    assert f"{var}.settingsSection = " in CAT, var

# --- Dead names deleted (primary survives / never used).
DEAD = {
    "tweaks/themer.m": [
        "purgeCachedImagesForIcons:", "removeImageForDescriptor:",
        '"_setIconImage:"', '"rootFolderViewController"',
        "applicationIconForDisplayIdentifier:", "_leafIconForIdentifier:",
        '"invalidateIconImageCache"', '"_invalidateIconImageCache"',
        '"noteIconImageDidChange"', '"_noteIconImageDidChange"',
        '"_reloadIconImage"', "cachePurged",
    ],
    "tweaks/gravitylite.m": ['"rootFolderViewController"'],
    "tweaks/axonlite.m": [
        "toggleFilteringForSectionIdentifier:shouldFilter:",
        "gAxonClvcCanToggleFilter", "gAxonModelCanToggleFilter",
        '"structuredListViewController"',
        '"_notificationListViewController"',
        "removeNotificationRequest:forCoalescedNotification:",
        "AXNSelStructuredListViewController",
        "AXNSelRemoveNotificationRequestCoalesced",
    ],
    "tweaks/sb_materials.m": ['@"ControlCenterUIKit"'],
    "tweaks/app_switcher.m": [
        "SBMainSwitcherViewController",
        '"deleteAppLayoutsMatchingBundleIdentifier:"',
    ],
    "tweaks/switcher_autoclose.m": [
        "SBMainSwitcherViewController",
        '"deleteAppLayoutsMatchingBundleIdentifier:"',
    ],
    "tweaks/respring.m": ['"_relaunchSpringBoardNow"', '"relaunchSpringBoard"'],
    "tweaks/statbar.m": ["walk_for_clock"],
    "tweaks/nicebarlite.m": [
        "gNBLSetTextColorSel", "gNBLPerformMainSel",
        "gNBLUIVisualEffectViewClass", "gNBLUIBlurEffectClass",
    ],
}
for rel, needles in DEAD.items():
    text = read(rel)
    for needle in needles:
        assert needle not in text, f"{needle} still in {rel}"

# --- Surviving primaries the deletions relied on.
themer = read("tweaks/themer.m")
for primary in ('"removeAllImages"', '"updateImageForIcon:"',
                '"applicationIconForBundleIdentifier:"',
                '"setOverrideImage:"', '"setIconImage:"', '"setImage:"',
                "cacheUpdated"):
    assert primary in themer, primary
axon = read("tweaks/axonlite.m")
for primary in ('"CSCombinedListViewController"',
                '"notificationListViewController"',
                '"_structuredListViewController"',
                '"removeNotificationRequest:"'):
    assert primary in axon, primary
assert '"SBMainSwitcherControllerCoordinator"' in read("tweaks/app_switcher.m")
assert '"_deleteAppLayoutsMatchingBundleIdentifier:"' in read("tweaks/switcher_autoclose.m")
assert '"exitAndRelaunch:"' in read("tweaks/respring.m")
assert '@"ControlCenterUI"' in read("tweaks/sb_materials.m")

# --- Legacy-primary names kept deliberately, with reason in code.
assert '"NCNotificationCombinedListViewController"' in axon
assert "legacy-primary" in read("tweaks/sb_materials.m")
assert 'r_class("SBUIController")' in read("tweaks/sb_materials.m")
strip = read("tweaks/experimental/stagestrip.m")
assert 'r_class("SBSceneManagerCoordinator")' in strip
assert '"mainDisplaySceneManager"' in strip
assert "legacy-primary" in strip
assert '"sceneManager"' in strip  # iOS 27 successor route stays

# --- Brace balance on every file this task touched (cheap syntax smoke).
for rel in list(DEAD) + ["SettingsViewController.m", "installer/PackageCatalog.m",
                         "ios27_availability.m", "tweaks/experimental/stagestrip.m"]:
    text = read(rel)
    assert text.count("{") == text.count("}"), rel

print("axon/stagestrip wiring + dead-name tests OK")
