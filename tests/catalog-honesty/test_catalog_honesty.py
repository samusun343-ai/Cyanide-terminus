#!/usr/bin/env python3
"""Catalog honesty (item 8): Powercuff deprecation, iOS27-packaged-but-
blocked description labels, and Gravity Lite package parity.

Static checks only. The blocked set is derived from ios27_availability.m so
a newly blocked package without a description label fails here.
"""
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[2]
CY = ROOT / "Cyanide"
CAT = (CY / "installer/PackageCatalog.m").read_text()
AVAIL = (CY / "ios27_availability.m").read_text()

# --- Helpers label from the same availability reason that disables install.
assert 'static NSString *catalog_blocked_short(NSString *description, NSString *reason)' in CAT
assert 'static NSString *catalog_blocked_long(NSString *description, NSString *reason)' in CAT
assert CAT.count("if (!reason) return description;") == 2
assert '@"Unavailable on iOS 27 \\u2014 %@"' in CAT
assert '@"Unavailable on iOS 27. %@\\n\\n%@"' in CAT

# --- Every iOS27-blocked static package wraps short AND long descriptions.
blocked = re.findall(r"(kSettings\w+):\s+k(?:Live|Process|Adapt|Files),", AVAIL)
assert blocked, "no blocked keys parsed from ios27_availability.m"
# RepoTweaks has no static package (dynamic repo packages, checked below);
# Powercuff gets the stronger deprecated label (checked below); CarPlay is
# a DirectTool with enabledKey:nil, blocked via its settings section.
for key in blocked:
    if key in ("kSettingsRepoTweaksEnabled", "kSettingsPowercuffEnabled",
               "kSettingsCarPlayWithoutSiriEnabled"):
        continue
    for fn in ("catalog_blocked_short", "catalog_blocked_long"):
        assert f"{fn}(@" in CAT and f"ios27_unavailable_key({key}))" in CAT, \
            f"{key} missing {fn} label"
        # short and long both: the reason expression appears at least twice
    assert CAT.count(f"ios27_unavailable_key({key})") >= 2, key
for section in ("kSecCarPlay", "kSecLocationSim"):
    assert CAT.count(f"ios27_unavailable_section({section})") >= 2, section
# Old one-off SpringBoard Tools short-text ternary is gone (wrapper labels it).
assert 'iosMajor >= 27 ? @"Not adapted to iOS 27 yet"' not in CAT

# --- Repo packages: same labelling, repo Powercuff deprecated like built-in.
assert "NSString *nativeKey = repotweaks_native_enabled_key(url, tweakID);" in CAT
assert "repoShort = catalog_blocked_short(repoShort, ios27Reason);" in CAT
assert "repoShort = catalog_deprecated_short(repoShort);" in CAT
assert "deprecatedPowercuff ? kPowercuffDeprecatedReason : ios27Reason" in CAT

# --- Powercuff: deprecated, no target class, visible-but-disabled (not hidden).
assert "CPMSHelper target class was not" in CAT
assert "iOS 27.0.1 (24A446) shared cache" in CAT
assert "catalog_deprecated_short(nil)" in CAT
assert '? @"Deprecated" : @"System"' in CAT
assert '[pkg.identifier isEqualToString:@"com.darksword.powercuff"]' in CAT
assert "reason = kPowercuffDeprecatedReason;" in CAT
# Hiding it would remove the uninstall path and the explanation.
assert "powercuff.creatorOnly" not in CAT
assert "powercuff.experimental" not in CAT
# The claim is grounded: powercuff.m's only apply path looks up CPMSHelper.
powercuff_m = (CY / "tweaks/powercuff.m").read_text()
assert 'r_class("CPMSHelper")' in powercuff_m

# --- Final loop keeps pre-existing beta/experimental warnings under the
#     iOS27 banner instead of replacing them.
assert "pkg.unstableWarning.length &&" in CAT
assert "reason, pkg.unstableWarning]" in CAT

# --- Gravity Lite package parity.
assert '@"com.darksword.gravitylite"' in CAT
assert "enabledKey:kSettingsGravityLiteEnabled" in CAT
assert "gravityLite.settingsSection = kSecGravityLite;" in CAT
assert "static const NSInteger kSecGravityLite      = SectionGravityLite;" in CAT
assert re.search(r"axon,\s+gravityLite,", CAT), "gravityLite not in package list"
# Parity is only honest because the wiring already exists and it is not
# iOS27-blocked: enabled key absent from the blocked table, apply/stop in
# the run actions and cleanup entry.
assert "kSettingsGravityLiteEnabled" not in blocked
settings_m = (CY / "SettingsViewController.m").read_text()
assert "settings_enabled_tweak_should_run(d, kSettingsGravityLiteEnabled" in settings_m
assert '{ kSettingsGravityLiteEnabled, "Gravity Lite"' in settings_m
# No unavailable label on Gravity Lite itself.
gravity_block = CAT[CAT.index("Package *gravityLite ="):]
gravity_block = gravity_block[:gravity_block.index("isNew:")]
assert "catalog_blocked_" not in gravity_block
assert "Restore Icon Layout" in gravity_block

# --- Catalog identifiers stay unique.
ids = re.findall(r'initWithIdentifier:@"([^"]+)"', CAT)
assert len(ids) == len(set(ids)), [i for i in ids if ids.count(i) > 1]

print("catalog honesty tests OK")
