#!/usr/bin/env python3
"""PTDomain curation Phase A (item 2): catalog, grouped picker,
curated rows, read-only probe.

Static only. The catalog is the single source for the 68 domains
and the 29 curated properties; the picker and the SpringBoard-side
registration both iterate it, and the probe sends no setter.
"""
import pathlib, re, sys
from collections import Counter

ROOT = pathlib.Path(__file__).resolve().parents[2]
CY = ROOT / "Cyanide"
catalog_h = (CY / "tweaks/pt_domain_catalog.h").read_text()
catalog_m = (CY / "tweaks/pt_domain_catalog.m").read_text()
sb_h = (CY / "tweaks/sb_internal_settings.h").read_text()
sb_m = (CY / "tweaks/sb_internal_settings.m").read_text()
settings = (CY / "SettingsViewController.m").read_text()
pbxproj = (ROOT / "Cyanide.xcodeproj/project.pbxproj").read_text()

failures = []
def check(name, ok):
    if not ok:
        failures.append(name)

# --- Domain table: 68 unique, grouped 37 / 11 / 20, 6 curated.
domains = re.findall(
    r'\{\s*"([A-Za-z0-9_]+)",\s*(?:"([^"]+)"|NULL),\s*'
    r'(PTDomainGroup\w+),\s*(true|false)\s*\}', catalog_m)
check("68 domains in catalog", len(domains) == 68)
check("domain names unique", len({d[0] for d in domains}) == 68)
check("group counts SpringBoard/Other/UIKit = 37/11/20",
      Counter(d[2] for d in domains) == {
          "PTDomainGroupSpringBoard": 37,
          "PTDomainGroupOtherFrameworks": 11,
          "PTDomainGroupUIKitInSpringBoard": 20})
curated_domains = {d[0] for d in domains if d[3] == "true"}
check("curated domains are the six with curated properties",
      curated_domains == {"SBAmbientDomain", "SBAppSwitcherDomain",
                          "SBIdleTimerDomain", "SBPIPSettingsDomain",
                          "SBReachabilityDomain", "SBSpotlightDomain"})
check("curated domains have friendly names, others do not",
      all(bool(d[1]) == (d[3] == "true") for d in domains))
# Spot-check the SBH/SBF classification trap: SBHUD/SBHomeGesture are
# SpringBoard, SBHHomeScreen/SBFHomeGrabber are other frameworks.
by_name = {d[0]: d for d in domains}
for name, group in (("SBHUDDomain", "PTDomainGroupSpringBoard"),
                    ("SBHomeGestureDomain", "PTDomainGroupSpringBoard"),
                    ("SBHHomeScreenDomain", "PTDomainGroupOtherFrameworks"),
                    ("SBFHomeGrabberDomain", "PTDomainGroupOtherFrameworks"),
                    ("CSLockScreenDomain", "PTDomainGroupOtherFrameworks"),
                    ("_UIWindowSceneActivationSettingsDomain",
                     "PTDomainGroupUIKitInSpringBoard")):
    check(f"{name} in {group}", by_name[name][2] == group)

# --- Curated properties: exactly the 29 confirmed entries.
curated_block = catalog_m[catalog_m.index("kPTCuratedProperties"):]
curated_block = curated_block[:curated_block.index("\n};")]
entries = re.findall(
    r'\{\s*"([^"]*)",\s*(?:"([^"]+)"|NULL),\s*\n?\s*"([^"]+)",\s*'
    r"'([Bd])',", curated_block)
# Some entries wrap child/property across lines differently; fall
# back to a whitespace-tolerant parse if the strict one undercounts.
if len(entries) != 29:
    entries = [(d, c or None, p, t) for d, c, p, t in re.findall(
        r'\{\s*"([^"]*)",\s*(?:"([^"]+)"|NULL),?\s*"([^"]+)",\s*'
        r"'([Bd])',", curated_block, re.S)]
got = {(d, c or None, p, t) for d, c, p, t in entries}
pip = ("SBPIPSettingsDomain", "interactionSettings")
app = ("SBAppSwitcherDomain", None)
expected = {
    ("", "attentionAwarenessSettings", "shouldUseAttentionSensor", "B"),
    ("SBReachabilityDomain", None, "allowOnAllDevices", "B"),
    ("SBReachabilityDomain", None, "yOffsetFactor", "d"),
    ("SBIdleTimerDomain", None, "disableIdleTimer", "B"),
    ("SBIdleTimerDomain", None, "overrideIdleTimer", "B"),
    ("SBIdleTimerDomain", None, "durationInterval", "d"),
    (*pip, "stashingEnabled", "B"),
    (*pip, "alwaysStartAtSmallestSize", "B"),
    (*pip, "panGestureEnabled", "B"),
    (*pip, "pinchGestureEnabled", "B"),
    (*pip, "rotationGestureEnabled", "B"),
    (*pip, "shouldStashOnTransitionToSwitcher", "B"),
    (*pip, "shouldStashOnTransitionToHomescreen", "B"),
    (*pip, "defaultContentSizeResetTimeout", "d"),
    (*pip, "inFlightHitTestPadding", "d"),
    (*app, "showFloats", "B"),
    (*app, "simplicityOptionNoLabels", "B"),
    (*app, "simplicityOptionNoIcons", "B"),
    (*app, "simplicityOptionNoBlurs", "B"),
    (*app, "simplicityOptionNoShadows", "B"),
    (*app, "simplicityOptionNoControlCenter", "B"),
    (*app, "simplicityOptionNoSnapshots", "B"),
    (*app, "simplicityOptionNoCrossfade", "B"),
    (*app, "simplicityOptionNoSnapshotBkg", "B"),
    (*app, "gridSwitcherPageScale", "d"),
    (*app, "deckSwitcherPageScale", "d"),
    ("SBAppSwitcherDomain", "centerWindowSizingSettings",
     "useCustomSizingForNewWindows", "B"),
    ("SBAmbientDomain", None, "enableSuppression", "B"),
    ("SBSpotlightDomain", None, "minTranslationToShowSpotlight", "d"),
}
check("29 curated properties", len(entries) == 29 and len(expected) == 29)
check("curated set is exactly the confirmed 29", got == expected)
if got != expected:
    print("  missing:", sorted(expected - got))
    print("  extra:", sorted(got - expected))
check("22 bool + 7 double curated properties",
      Counter(t for *_x, t in got) == {"B": 22, "d": 7})
excluded = {"homeGestureEnabled", "disableSystemGestures", "switcherStyle",
            "simplicityOptions", "freePositioning", "idleTimerDuration",
            "reachabilityDefaultKeepAlive", "reachabilityInteractiveKeepAlive",
            "warnInterval", "unlockedIdleTimerCap",
            "fullWidthScaleFactor", "fullHeightScaleFactor",
            "minimumYDistanceForHomeOrAppSwitcher"}
check("excluded/unknown properties are not curated",
      not ({p for _d, _c, p, _t in got} & excluded)
      and not any(p.endswith("Outlet") for _d, _c, p, _t in got))
check("catalog records no invented defaults",
      "default" not in curated_block.lower().replace(
          "defaultcontentsizeresettimeout", ""))

# --- Single source: picker + registration iterate the catalog.
check("Settings imports the catalog",
      '#import "tweaks/pt_domain_catalog.h"' in settings)
check("sb_internal imports the catalog",
      '#import "pt_domain_catalog.h"' in sb_m)
check("no hand-maintained domain list in Settings",
      "SBAppSwitcherDomain" not in settings
      and "_UIWindowSceneActivationSettingsDomain" not in settings)
check("no hand-maintained domain list in sb_internal",
      "sbis_domain_class_names" not in sb_m)
check("registration iterates the catalog",
      "pt_domain_catalog_count()" in sb_m
      and "pt_domain_catalog_at(i)->className" in sb_m)

# --- Grouped picker: Curated first, then the three groups.
i = settings.index("- (void)presentSBInternalDomainPicker\n")
picker = settings[i:settings.index("\n}\n", i)]
check("picker offers Curated before the catalog groups",
      picker.index('@"Curated (%lu)"')
      < picker.index("pt_domain_group_title"))
check("picker counts come from the catalog",
      "pt_domain_catalog_count()" in picker
      and "groupCounts[info->group]++" in picker)
i = settings.index("- (void)presentSBInternalDomainPickerForGroup:")
group_picker = settings[i:settings.index("\n}\n", i)]
check("group picker filters by curated flag / group",
      "group < 0 ? !info->curated" in group_picker
      and "info->group != (PTDomainGroup)group" in group_picker)
check("group picker includes root in Curated",
      'if (group < 0) addDomain(@"");' in group_picker)
check("selection goes through selectSBInternalDomain:",
      "[weakSelf selectSBInternalDomain:domain];" in group_picker
      and "- (void)selectSBInternalDomain:(NSString *)domain" in settings)

# --- Curated rows at the top of sbInternalSettingsRows + probe row.
i = settings.index("- (NSArray<NSDictionary *> *)sbInternalSettingsRows")
rows = settings[i:settings.index("\n}\n", i)]
check("curated rows come before Open/Close",
      rows.index("Curated PTDomain properties (read-only)")
      < rows.index("Open SpringBoard Internal Settings"))
check("probe row present", '@"sbinternal-ptprobe"' in rows
      and "Probe Curated Properties (read-only)" in rows)
check("curated domain rows built from the catalog",
      "pt_curated_property_count()" in rows
      and '@"sbinternal-curated:"' in rows
      and "pt_domain_display_name" in rows)
check("rows offer no curated toggle (Phase A is read-only)",
      '@"kind": @"toggle"' not in rows)

# --- Probe: declared, read-only, logs class + value per property.
check("probe declared in sb_internal_settings.h",
      "bool sb_internal_pt_curated_probe_in_session(void);" in sb_h)
i = sb_m.index("static uint64_t sbis_pt_curated_root")
probe = sb_m[i:sb_m.index("\n}\n", sb_m.index(
    "bool sb_internal_pt_curated_probe_in_session(void)"))]
check("probe iterates the curated catalog",
      "pt_curated_property_count()" in probe
      and "pt_curated_property_at(i)" in probe)
check("probe resolves +rootSettings / SBPrototypeController root",
      '"rootSettings"' in probe and '"SBPrototypeController"' in probe)
check("probe reads bool via &0xff and double via struct_ret",
      "(value & 0xff)" in probe
      and "r_msg2_main_struct_ret(target, entry->property" in probe)
check("probe logs [PTCUR] value + root/target class + summary",
      "[PTCUR] %s." in probe and "rootClass=%s" in probe
      and "targetClass=%s" in probe
      and "probe done: read=%zu missing=%zu total=%zu" in probe)
check("probe sends no setter and touches no defaults/gates",
      not re.search(r'"(?:_)?set[A-Z][A-Za-z]*:"', probe)
      and "PTDefaults" not in probe and "sbis_log_gates" not in probe
      and "NSUserDefaults" not in probe)

# --- Probe action wiring: dispatch + scoped run.
check("probe action constant",
      'kSettingsSBInternalPTProbeAction = @"SBInternalPTProbeAction"'
      in settings)
check("dispatch handles probe + curated selection",
      '@"sbinternal-ptprobe"' in settings
      and 'hasPrefix:@"sbinternal-curated:"' in settings
      and "sb_internal_pt_curated_probe_in_session()" in settings)
check("scoped run knows the probe action",
      settings.count("runPTDomainProbe") >= 5
      and '@"ptdomain-probe"' in settings
      and "Probing curated PTDomain properties" in settings)

# --- Xcode project: synchronized group auto-includes new files, so
# no pbxproj edit is needed (or present) for the catalog.
check("Cyanide folder is a synchronized root group",
      "PBXFileSystemSynchronizedRootGroup" in pbxproj
      and "path = Cyanide;" in pbxproj)
check("catalog not hand-listed in pbxproj (auto-included)",
      "pt_domain_catalog" not in pbxproj)

if failures:
    print("ptdomain curation FAIL:")
    for name in failures:
        print(f"  - {name}")
    sys.exit(1)
print("ptdomain curation ok")
