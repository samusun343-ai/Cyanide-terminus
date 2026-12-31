#!/usr/bin/env python3
"""Static checks: overnight item 7 (overlay stop cleanup, applied to
mascot/livewp/lockglyph) + item 10 small also-writes
(control_center/sb_materials/appswitchergrid).

Confirmed names only. Where a write has no confirmed value or signal
(appswitchergrid metrics, control-center completion block), the check
asserts the honest subset instead: diag-read / canBePresented gate,
and explicitly no invented writes.
"""
import pathlib

ROOT = pathlib.Path(__file__).resolve().parents[2]
T = ROOT / "Cyanide/tweaks"
MASCOT = (T / "mascot.m").read_text()
LIVEWP = (T / "livewp.m").read_text()
LOCKGLYPH = (T / "lockglyph.m").read_text()
CC = (T / "control_center.m").read_text()
SBMAT = (T / "sb_materials.m").read_text()
GRID = (T / "appswitchergrid.m").read_text()


def segment(src, start, end):
    i = src.index(start)
    return src[i:src.index(end, i)]


# --- Mascot stop: detach view/scene/recognizers, not just hide window ---
stop = segment(MASCOT, "bool mascot_stop_in_session(void)",
               "void mascot_forget_remote_state")
for sel in ('"setPlaying:"', '"removeGestureRecognizer:"',
            '"removeAllAnimations"', '"removeFromSuperview"',
            '"setScene:"', '"setWindowScene:"'):
    assert sel in stop, sel
# view detached before the state dictionary is cleared
assert stop.index('"removeFromSuperview"') \
    < stop.index('m_assoc_set(app, "cyanideMascotState", 0)')
assert stop.index('"setScene:"') \
    < stop.index('m_assoc_set(app, "cyanideMascotState", 0)')
# new sends are responds-guarded
assert 'r_responds(view, "removeFromSuperview")' in stop
assert 'r_responds(view, "setScene:")' in stop
assert 'r_responds(view, "removeGestureRecognizer:")' in stop

# --- LiveWP stop: hide+detach layers, end looping/buffering ---
stop = segment(LIVEWP, "bool livewp_stop_in_session(void)",
               "bool livewp_repair_in_session")
assert stop.count('"removeFromSuperlayer"') >= 2
assert '"setHidden:"' in stop
assert '"disableLooping"' in stop
assert '"replaceCurrentItemWithPlayerItem:"' in stop
# item cleared only after layers detached (no black-frame flash)
assert stop.index('"removeFromSuperlayer"') \
    < stop.index('"replaceCurrentItemWithPlayerItem:"')
# partial published state (no player) still detaches its layers
assert "livewp_dict_get(dict, \"homeLayer\")" in stop
assert stop.index("livewp_state_dict()") \
    < stop.index("reason=not-configured")
# attach-failure cleanup is also a detach safety net
cleanup = segment(LIVEWP, "static void livewp_cleanup(void)\n{", "\n}\n")
assert cleanup.count('"removeFromSuperlayer"') == 2
assert cleanup.index('"removeFromSuperlayer"') \
    < cleanup.index("g_livewp_home_layer = 0")

# --- LockGlyph stop: hide+detach views, stop sound, drop items ---
stop = segment(LOCKGLYPH, "static bool lg_stop_locked",
               "bool lockglyph_stop_in_session")
for sel in ('"setHidden:"', '"removeAllAnimations"',
            '"removeFromSuperview"', '"pause"',
            '"replaceCurrentItemWithPlayerItem:"', '"disableLooping"'):
    assert sel in stop, sel
assert 'lg_dict_get(state, "soundPlayer")' in stop
assert 'r_responds(soundPlayer, "stop")' in stop
# stock glyph alpha/hidden restore still present, after view detach
assert '"origAlpha"' in stop and '"origHidden"' in stop
assert stop.index('"removeFromSuperview"') < stop.index('"origLockView"')
# state cleared last
assert stop.index('"soundPlayer"') \
    < stop.index('lg_assoc_set(iconView, "cyanideLockGlyphState", 0)')

# --- Control Center: dead fallback gone, canBePresented gate ---
# (the name may remain in the explanatory comment, never as a send)
assert '"sharedInstanceIfExists"' not in CC
assert 'cc_bool(cc, "canBePresented") == 0' in CC
# already-presented does not trip the gate; unknown (-1) does not gate
assert 'cc_bool(cc, "isPresented") != 1' in CC
# 1-arg forms + state-poll verdict kept (nil completion unconfirmed)
assert '"presentAnimated:"' in CC and '"dismissAnimated:"' in CC
assert '"presentAnimated:completion:"' not in CC
assert "isPresentedOrDismissing" in CC and "canBePresented=%d" in CC

# --- sb_materials: backdrop view also-write, same recipe name ---
backdrop = segment(SBMAT, "static void sbmat_reload_home_backdrop",
                   "#pragma mark - Items and apply")
assert '"setMaterialRecipeName:"' in backdrop
assert '"_updateBackdropViewIfNeeded"' in backdrop
assert '"materialRecipeName"' in backdrop  # re-asserts its own name
assert 'r_responds_main(backdrop, "setMaterialRecipeName:")' in backdrop
# only for a recipe this apply manages
assert "[names containsObject:recipe]" in backdrop
# material view re-read after the update (it may have been replaced),
# before the layer reload
assert backdrop.index('"_updateBackdropViewIfNeeded"') \
    < backdrop.index('material = r_ivar_value(backdrop, "_materialView")') \
    < backdrop.index("sbmat_reload_view(material, true)")
# snapshot invalidation kept
assert '"_invalidateBackdropSnapshot"' in backdrop

# --- AppSwitcherGrid: diag-read metrics, no invented writes ---
for getter in ('"gridSwitcherPageScale"', '"deckSwitcherPageScale"',
               '"gridSwitcherHorizontalInterpageSpacingPortrait"',
               '"gridSwitcherHorizontalInterpageSpacingLandscape"',
               '"gridSwitcherVerticalNaturalSpacingPortrait"',
               '"gridSwitcherVerticalNaturalSpacingLandscape"'):
    assert getter in GRID, getter
assert "asg_diag_grid_metrics();" in GRID
assert '"_switcherController"' in GRID and '"appSwitcherSettings"' in GRID
for setter in ("setGridSwitcherPageScale", "setDeckSwitcherPageScale",
               "setGridSwitcherHorizontalInterpageSpacing",
               "setGridSwitcherVerticalNaturalSpacing"):
    assert setter not in GRID, setter

print("overlay stop cleanup + item10 static checks passed")
