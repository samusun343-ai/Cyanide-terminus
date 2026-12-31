#!/usr/bin/env python3
"""Static checks: overnight-remaining A6/A8/A9/A10.

A6 sb_internal PTDefaults volume/ringer ShowsUI setters + Hide
restore of captured originals; A8 mascot/livewp/lockglyph
also-writes; A9 camera twin-key pairing; A10 one-way-write honesty
(lara restore, test_recipes/ota labelling). Confirmed names only;
no SettingsViewController/stage_manager edits.
"""
import pathlib

ROOT = pathlib.Path(__file__).resolve().parents[2]
T = ROOT / "Cyanide/tweaks"
SB = (T / "sb_internal_settings.m").read_text()
MASCOT = (T / "mascot.m").read_text()
LIVEWP = (T / "livewp.m").read_text()
LOCKGLYPH = (T / "lockglyph.m").read_text()
CAM = (T / "camera_hidden.m").read_text()
LARA = (T / "lara_tools.m").read_text()
LARAVC = (ROOT / "Cyanide/LaraViewController.m").read_text()
RECIPES = (T / "test_recipes.m").read_text()
OTA = (T / "darksword_ota.m").read_text()


def segment(src, start, end):
    i = src.index(start)
    return src[i:src.index(end, i)]


# --- A6: all six PTDefaults setters written, originals first ---
for setter in ("setPrototypeSettingsEnabled:", "setActivePrototypingEnabled:",
               "setVolumeUpShowsUI:", "setVolumeDownShowsUI:",
               "setRingerSwitchShowsUI:", "setRingerButtonShowsUI:"):
    assert f'"{setter}"' in SB, setter
# remote setter is DSC-absent: never written
assert '"setRemotePrototypingEnabled:"' not in SB
gates = segment(SB, "static void sbis_log_gates",
                "static bool sbis_try_proper_route")
assert gates.index("sbis_pt_capture_originals(defaults)") \
    < gates.index("kSBISPTDefaultsKeys[i].setter")
assert "after set=" in gates  # readback per key
# capture is once-only (existing cache wins)
capture = segment(SB, "static void sbis_pt_capture_originals",
                  "static void sbis_pt_restore_originals")
assert 'if (sbis_assoc_get(app, "cyanideSBInternalPTDefaultsOriginals")) return;' in capture
# Hide restores + clears cache, even with no substitute-window state
hide = segment(SB, "bool sb_internal_settings_hide_in_session(void)",
               "void sb_internal_settings_forget_remote_state")
assert "sbis_pt_restore_originals();" in hide
assert hide.index("sbis_pt_restore_originals();") \
    < hide.index('sbis_assoc_get(app, "cyanideSBInternalSettingsState")')
restore = segment(SB, "static void sbis_pt_restore_originals",
                  "static void sbis_log_gates")
assert 'sbis_assoc_set(app, "cyanideSBInternalPTDefaultsOriginals", 0)' in restore
assert "readback" in restore
# forget deliberately keeps SB state for Hide (documented, logged)
forget = segment(SB, "void sb_internal_settings_forget_remote_state(void)",
                 "// PTDomain curation")
assert "kept for Hide/restore" in forget

# --- A8 mascot: POV (built-in always, user only if none), default
# lighting fallback, explicit omni colour ---
assert '"setAutoenablesDefaultLighting:"' in MASCOT
assert 'r_responds(view, "pointOfView")' in MASCOT
assert "if (!userModel || !r_is_objc_ptr(currentPOV))" in MASCOT
assert "m_color(1.0, 1.0, 1.0)" in MASCOT

# --- A8 livewp: muted/masks already there; actionAtItemEnd only
# without looper, contentsScale + black background on layers ---
assert '"setMuted:"' in LIVEWP and '"setMasksToBounds:"' in LIVEWP
helper = segment(LIVEWP, "static void livewp_set_action_at_item_end",
                 "static bool livewp_create_player")
assert "r_is_objc_ptr(looper)) return;" in helper
assert '"setActionAtItemEnd:", 1' in helper  # Pause
assert LIVEWP.count("livewp_set_action_at_item_end(") == 3  # def + create + swap
layer = segment(LIVEWP, "static uint64_t livewp_make_layer",
                "static bool livewp_create_player")
assert '"setContentsScale:"' in layer
assert '"blackColor"' in layer and '"setBackgroundColor:"' in layer

# --- A8 lockglyph: autoresizing, actionAtItemEnd loop-off only,
# sound volume float ---
assert '"setAutoresizingMask:", 1 | 4 | 8 | 32' in LOCKGLYPH
assert 'if (!config.loop && r_responds(player, "setActionAtItemEnd:"))' in LOCKGLYPH
assert "float volume = 1.0f;" in LOCKGLYPH
assert 'r_responds(soundPlayer, "setVolume:")' in LOCKGLYPH

# --- A9 camera twins paired in one write, per-key originals ---
for a, b in (("CAMUserPreferenceEnableHistogram",
              "CAMFeatureDevelopmentEnableHistogram"),
             ("CAMUserPreferenceEnableFrontRearSimultaneousVideo",
              "CAMFeatureDevelopmentFrontRearSimultaneousVideo"),
             ("CAMFeatureDevelopmentIntelligenceMode",
              "CAMUserPreferenceIntelligenceModeEnabled")):
    assert a in CAM and b in CAM, (a, b)
assert CAM.count("Toggled together") >= 6  # both rows of each pair
camset = segment(CAM, "BOOL cam_hidden_set", "BOOL cam_hidden_restore_all")
assert "cam_twin_key(key)" in camset
assert "cam_write(edits)" in camset  # one write for the pair
assert "if (plist[k] && !originals[k]) originals[k] = plist[k];" in camset
assert "for (NSString *k in keys) [originals removeObjectForKey:k];" in camset

# --- A10 lara: real restore, pid-keyed, UI disable rows ---
assert "bool lara_upside_down_disable_in_session(void)" in LARA
assert "bool lara_debug_overlay_disable_in_session(void)" in LARA
assert "g_lara_upside_orig_imps[5]" in LARA
assert "sbPid != g_lara_upside_pid" in LARA
assert "sbPid != g_lara_overlay_pid" in LARA
assert '"removeGestureRecognizer:"' in LARA
# capture before swap in both enables
up = segment(LARA, "bool lara_upside_down_enable_in_session(void)",
             "bool lara_upside_down_disable_in_session")
assert up.index("g_lara_upside_orig_imps[i] = lara_method_imp") \
    < up.index("lara_set_imp(home, imp6)")
assert "Disable Debug Overlay" in LARAVC
assert "Disable Upside Down" in LARAVC
assert "lara_debug_overlay_disable_in_session()" in LARAVC
assert "lara_upside_down_disable_in_session()" in LARAVC

# --- A10 test_recipes / ota: labelled one-way, no invented reset ---
assert "No reset exists" in RECIPES
assert "not a" in RECIPES and "verified undo" in RECIPES
assert "SUQueryCustomerBuilds set to YES (one-way" in OTA
assert "internal flags cleared" in OTA and "(one-way" in OTA

print("overnight-a6-a10 static checks passed")
