#!/usr/bin/env python3
"""Static checks: overnight item 7 (overlay stop cleanup, applied to
mascot/livewp/lockglyph and statbar/nsbar/nicebarlite) + item 10 small
also-writes (control_center/sb_materials/appswitchergrid).

statbar/nsbar/nicebarlite are iOS27 kLive-gated; the cleanup is still
asserted so stop is correct when the gate lifts.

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
STATBAR = (T / "statbar.m").read_text()
NSBAR = (T / "nsbar.m").read_text()
NBL = (T / "nicebarlite.m").read_text()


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

# --- StatBar stop: hide+detach label, detach window from scene ---
stop = segment(STATBAR, "bool statbar_stop_in_session(void)",
               "void statbar_forget_remote_state")
for sel in ('"setHidden:"', '"removeFromSuperview"', '"setWindowScene:"'):
    assert sel in stop, sel
# label found by tag, cached global as fallback; partial state (assoc
# lost) still detaches the cached window
assert '"viewWithTag:", kStatBarOverlayTag' in stop
assert "label = gStatBarOverlayLabel" in stop
assert "win = gStatBarOverlayWindow" in stop
# detach before the association/global state is cleared
assert stop.index('"removeFromSuperview"') \
    < stop.index('"setWindowScene:"') \
    < stop.index('"objc_setAssociatedObject", app, assocKey, 0')
assert stop.index('"setWindowScene:"') < stop.index("gStatBarOverlayWindow = 0")
# new sends are responds-guarded
assert 'r_responds_main(label, "removeFromSuperview")' in stop
assert 'r_responds_main(win, "setWindowScene:")' in stop
# label shrink-to-fit + non-opaque window on install/reuse
style = segment(STATBAR, "static void statbar_apply_overlay_style",
                "static bool statbar_apply_overlay_layout")
assert '"setAdjustsFontSizeToFitWidth:", 1' in style
assert '"setMinimumScaleFactor:", 0.7' in style
assert STATBAR.count('"setOpaque:", 0') == 2  # fresh + cached window

# --- NSBar stop: same detach; dead hit-test probes deleted ---
stop = segment(NSBAR, "bool nsbar_stop_in_session(void)",
               "void nsbar_forget_remote_state")
for sel in ('"setHidden:"', '"removeFromSuperview"', '"setWindowScene:"'):
    assert sel in stop, sel
assert '"viewWithTag:", kNSBarOverlayTag' in stop
assert "label = gNSBarOverlayLabel" in stop
assert "win = gNSBarOverlayWindow" in stop
assert stop.index('"removeFromSuperview"') \
    < stop.index('"setWindowScene:"') \
    < stop.index('"objc_setAssociatedObject", app, assocKey, 0')
assert stop.index('"setWindowScene:"') < stop.index("gNSBarOverlayWindow = 0")
assert 'r_responds_main(label, "removeFromSuperview")' in stop
assert 'r_responds_main(win, "setWindowScene:")' in stop
# the five unconfirmed hit-test setter names are gone entirely;
# click-through is setUserInteractionEnabled:0
for sel in ("_setWindowIgnoresHitTest:", "setWindowIgnoresHitTest:",
            "_setIgnoresHitTesting:", "setIgnoresHitTesting:",
            "setIgnoresHitTest:"):
    assert sel not in NSBAR, sel
click = segment(NSBAR, "static void nsbar_make_window_click_through",
                "static uint64_t nsbar_overlay_font")
assert '"setUserInteractionEnabled:", 0' in click
assert '"setOpaque:", 0' in click  # fresh + cached window via this helper
style = segment(NSBAR, "static void nsbar_apply_overlay_style",
                "static bool nsbar_valid_screen_length")
assert '"setAdjustsFontSizeToFitWidth:", 1' in style
assert '"setMinimumScaleFactor:", 0.7' in style
assert '"setAdjustsFontSizeToFitWidth:", 0' not in NSBAR

# --- NiceBarLite stop: every slot label detached, window off scene ---
stop = segment(NBL, "bool nicebarlite_stop_in_session(void)",
               "void nicebarlite_forget_remote_state")
for sel in ('"setHidden:"', '"removeFromSuperview"', '"setWindowScene:"'):
    assert sel in stop, sel
# all slots, global first then by-tag fallback; partial state detaches
assert "for (int i = 0; i < NiceBarLiteSlotCount; i++)" in stop
assert "label = gNBLLabels[i]" in stop
assert '"viewWithTag:", kNBLBaseTag + i' in stop
assert "win = gNBLWindow" in stop
assert stop.index('"removeFromSuperview"') \
    < stop.index('"setWindowScene:"') \
    < stop.index('"objc_setAssociatedObject", app, assocKey, 0')
assert stop.index('"setWindowScene:"') \
    < stop.index("nicebarlite_forget_remote_state();")
assert 'r_responds_main(label, "removeFromSuperview")' in stop
assert 'r_responds_main(win, "setWindowScene:")' in stop
# explicit single-line label config + non-opaque window
style = segment(NBL, "static void nbl_apply_label_style",
                "static void nbl_refresh_text_colors")
assert '"setNumberOfLines:", 1' in style
assert '"setLineBreakMode:", 4' in style
click = segment(NBL, "static void nbl_make_window_click_through",
                "static void nbl_purge_legacy_window_views")
assert '"setOpaque:", 0' in click
assert '"setUserInteractionEnabled:", 0' in click

print("overlay stop cleanup + item10 static checks passed")
