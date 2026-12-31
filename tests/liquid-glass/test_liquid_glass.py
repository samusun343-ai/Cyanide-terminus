#!/usr/bin/env python3
"""Liquid Glass item 1: specular/shadow rows back, dock/lock-screen held off.

Static only. The four confirmed specular/shadow keys are re-enabled, while
SBDisableGlassDock (grey dock) and SBDisallowGlassLockScreen (unverified)
stay out of the rows, glass-restore still writes all six keys @NO, and the
darksword hide-dock-background _applyGlass force-zero is decoupled from the
Liquid Glass entry macro.
"""
import pathlib, re, sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
CY = ROOT / "Cyanide"
header = (CY / "tweaks/preference_switches.h").read_text()
switches = (CY / "tweaks/preference_switches.m").read_text()
darksword = (CY / "tweaks/darksword_tweaks.m").read_text()
settings = (CY / "SettingsViewController.m").read_text()

failures = []
def check(name, ok):
    if not ok:
        failures.append(name)

# Split macro values.
for macro, value in (("CYANIDE_LIQUID_GLASS_AVAILABLE", 1),
                     ("CYANIDE_GLASS_DOCK_AVAILABLE", 0),
                     ("CYANIDE_DOCK_GLASS_FORCE_ZERO", 0)):
    check(f"{macro} is {value}",
          re.search(rf"^#define {macro} {value}$", header, re.M) is not None)

# Confirmed keys only, exactly as preference_switches.m defines them.
enabled = {
    "kCYSwitchNoDockHighlight": "SBDisableDockSpecular",
    "kCYSwitchNoFolderHighlight": "SBDisableFolderSpecular",
    "kCYSwitchNoWidgetHighlight": "SBDisableWidgetSpecular",
    "kCYSwitchNoGlassShadows": "SBExcludeAllClearGlassShadows",
}
held = {
    "kCYSwitchNoGlassDock": "SBDisableGlassDock",
    "kCYSwitchNoGlassLockScreen": "SBDisallowGlassLockScreen",
}
for const, key in {**enabled, **held}.items():
    check(f"{const} is {key}",
          re.search(rf'{const}\s*=\s*@"{key}"', switches) is not None)

# darksword _applyGlass force-zero decoupled from the Liquid Glass entry.
check("darksword does not gate _applyGlass on CYANIDE_LIQUID_GLASS_AVAILABLE",
      "#if CYANIDE_LIQUID_GLASS_AVAILABLE" not in darksword)
check("darksword gates _applyGlass on CYANIDE_DOCK_GLASS_FORCE_ZERO",
      re.search(r"#if CYANIDE_DOCK_GLASS_FORCE_ZERO\n(?:.*\n)*?\s*kept = kept && "
                r'ds_force_method_zero\("SBDockView", "_applyGlass"\);', darksword) is not None)

# Settings entry stays behind the (now on) Liquid Glass macro.
i = settings.index("- (NSArray<NSDictionary *> *)allTweakBundleRows")
rows_entry = settings[i:settings.index("\n}\n", i)]
check("Settings Liquid Glass entry gated by CYANIDE_LIQUID_GLASS_AVAILABLE",
      "#if CYANIDE_LIQUID_GLASS_AVAILABLE\n" in
      rows_entry[:rows_entry.index("@(SectionLiquidGlass)")])

# Rows: the four enabled choices are visible; the two held choices are
# inside #if CYANIDE_GLASS_DOCK_AVAILABLE (0), buttons outside it.
i = settings.index("- (NSArray<NSDictionary *> *)liquidGlassRows")
glass_rows = settings[i:settings.index("\n}\n", i)]
gate = glass_rows.find("#if CYANIDE_GLASS_DOCK_AVAILABLE")
endif = glass_rows.find("#endif", gate) if gate >= 0 else -1
check("SettingsViewController.m liquidGlassRows gates dock/lock-screen rows "
      "with #if CYANIDE_GLASS_DOCK_AVAILABLE ... #endif",
      0 <= gate < endif)
if 0 <= gate < endif:
    for const in enabled:
        check(f"{const} row is outside the dock/lock-screen gate",
              f"choice({const}" in glass_rows[:gate])
    for const in held:
        check(f"{const} row is inside the dock/lock-screen gate",
              f"choice({const}" in glass_rows[gate:endif]
              and glass_rows.count(f"choice({const}") == 1)
    for action in ("glass-apply", "glass-restore", "glass-read"):
        check(f"{action} button is outside the dock/lock-screen gate",
              f'@"{action}"' in glass_rows[endif:])

# Apply must not write the held keys (e.g. from a stale GlassChoice default);
# restore must write all six @NO so an older build's dock/lock-screen value
# can still be undone even though those rows are hidden.
i = settings.index("- (void)runSwitchAction:")
actions = settings[i:settings.index("\n}\n", i)]
def segment(start, end=None):
    a = actions.index(f'@"{start}"')
    return actions[a:actions.index(f'@"{end}"', a) if end else len(actions)]
apply_seg = segment("glass-apply", "glass-restore")
restore_seg = segment("glass-restore", "glass-read")
check("glass-apply does not write the held dock/lock-screen keys",
      not any(const in apply_seg for const in held)
      and ("glassChoicesAllOff:NO" in apply_seg
           or all(const in apply_seg for const in enabled)))

def restore_covers_all_six():
    bodies = [restore_seg]
    # A helper called from the restore branch (glassChoicesAllOff: included)
    # may build the six-key dict instead of the branch itself.
    for name in re.findall(r"\[self (\w+)", restore_seg):
        m = re.search(rf"^- \([^)]*\){name}\b", settings, re.M)
        if m:
            bodies.append(settings[m.start():settings.index("\n}\n", m.start())])
    return any(all(const in body for const in {**enabled, **held})
               and "@NO" in body for body in bodies)
check("SettingsViewController.m glass-restore writes all six keys @NO",
      restore_covers_all_six())

if failures:
    print("liquid glass FAIL:")
    for name in failures:
        print(f"  - {name}")
    sys.exit(1)
print("liquid glass ok")
