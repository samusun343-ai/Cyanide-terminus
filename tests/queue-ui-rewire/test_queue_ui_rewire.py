#!/usr/bin/env python3
"""Queue-first wiring for custom tweaks (static, no device needed).

Original Cyanide contract: Installer Activate/Deactivate goes through
PackageQueue; Settings sections hold configuration only; a run applies
the queued scope. Custom tweaks must not bypass that.
"""
import pathlib
ROOT = pathlib.Path(__file__).resolve().parents[2]
S = (ROOT / "Cyanide/SettingsViewController.m").read_text()
H = (ROOT / "Cyanide/SettingsViewController.h").read_text()
CAT = (ROOT / "Cyanide/installer/PackageCatalog.m").read_text()
TAB = (ROOT / "Cyanide/installer/MainTabBarController.m").read_text()

# 1. Terminus never auto-commits an enqueue.
assert "settings_install_right_away_allowed" in H
gate = S[S.index("BOOL settings_install_right_away_allowed(void)"):]
gate = gate[:gate.index("\n}\n")]
assert "terminus_backend_target_supported()) return NO" in gate
assert "settings_install_right_away_allowed()" in TAB
assert "boolForKey:kSettingsInstallRightAway" not in TAB

# 2. Custom toggle tweaks are Installer packages with Settings sections.
for ident, key, sec in [
    ("com.darksword.shylabels", "kSettingsShyLabelsEnabled", "kSecShyLabels"),
    ("com.darksword.cozybadges", "kSettingsCozyBadgesEnabled", "kSecCozyBadges"),
    ("com.darksword.stage-manager", "kSettingsStageManagerPersistent", "kSecStageManager"),
]:
    assert ident in CAT and f"enabledKey:{key}" in CAT and sec in CAT
    assert f"extern NSString * const {key};" in H

# 3. No master enable toggles in their Settings sections.
for title in ('@"Enable ShyLabels"', '@"Enable CozyBadges"',
              '@"Enable SB Internal Settings"'):
    assert title not in S, title

# 4. Stage Manager mode selection is configuration only: its handler
#    must not start a run or open a session.
i = S.index('hasPrefix:@"stagemgr-mode-"')
handler = S[i:S.index('hasPrefix:@"stset-"', i)]
assert "settings_run_pending_actions" not in handler
assert "stage_manager_enable_in_session" not in handler
assert "settings_note_package_configuration_changed" in handler
assert "stagemgr-persist-toggle" not in S
assert "stagemgr-disable" not in S

# 5. A scoped run for another tweak does not drag Stage Manager along.
i = S.index("BOOL runStageManagerEnable =")
run = S[i:S.index("BOOL runScreenTimeProbe", i)]
assert "settings_enabled_tweak_should_run(d, kSettingsStageManagerPersistent" in run

# 6. Non-SpringBoard target entry point exists and never substitutes
#    SpringBoard on Terminus.
assert "settings_process_tool_async" in H
i = S.index("void settings_process_tool_async(")
body = S[i:S.index("// Daemon Manager write", i)]
assert "TerminusDuoRemoteCallSupported()" in body
assert "init_remote_call(processName.UTF8String" in body


# 7. One-shot custom tools are DirectTools (visible, never queued).
for ident in ("com.darksword.network-tool", "com.darksword.screen-time-tool",
              "com.darksword.control-center-tool"):
    i = CAT.index(ident)
    assert "PackageInstallKindDirectTool" in CAT[i:i+1200], ident
print("queue ui rewire ok")
