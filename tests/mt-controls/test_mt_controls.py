#!/usr/bin/env python3
"""MT Patch B (+ sizingPolicy): stock-path window controls.

Plan: analysis/overnight-mt-plan.md sections 3-4. Controls move
through SBTopAffordanceViewController's own 5-arg
updateTopAffordanceContextMenuWithOptions:... via
r_msg2_main_raw5 (Patch A), with a live floor-style mask, stock
layout accepted only at style 2/3, and restore pushing
options=0/hidden=YES. sizingPolicy swaps SBApplication's
preferredSizingPolicy... onto the verified return-0 donor
selectedActionTypeForLeafAppLayout: @0x224a8acbc.
Static only, no device, no binary execution: the donor check
below only reads bytes from the DSC extract when present.
"""
import pathlib
import struct

ROOT = pathlib.Path(__file__).resolve().parents[2]
S = (ROOT / "Cyanide/tweaks/stage_manager.m").read_text()


def fn(start, end):
    i = S.index(start)
    return S[i:S.index(end, i)]


# 1. Layout struct is exactly the 32 bytes the signature copies.
assert "_Static_assert(sizeof(SMWindowControlsLayout) == 32" in S
layout = fn("typedef struct {\n    int64_t style;",
            "} SMWindowControlsLayout;")
assert "uint64_t underlaps;" in layout and "double margin[2];" in layout

# 2. Push helper: one raw5 call, fixed sizes in signature order
#    (options q, selectedActionType q, layout 32B, hidden B,
#    orientation q), ok/sent captured immediately after.
push = fn("static bool sm_push_top_affordance(",
          "typedef struct {\n    int overlays")
assert push.count("r_msg2_main_raw5(") == 1
sel = ("updateTopAffordanceContextMenuWithOptions:selectedActionType:"
       "layout:hidden:interfaceOrientation:")
assert len(sel) == 96 and sel.count(":") == 5
# Selector string appears exactly twice: helper + receiver check.
assert S.count('"updateTopAffordanceContextMenuWithOptions:') == 2
assert ('"updateTopAffordanceContextMenuWithOptions:selectedActionType:"\n'
        '        "layout:hidden:interfaceOrientation:"') in push
order = [push.index(x) for x in (
    "&options, sizeof(options)",
    "&selectedActionType, sizeof(selectedActionType)",
    "&layout, sizeof(layout)",
    "&hid, sizeof(hid)",
    "&orientation, sizeof(orientation)")]
assert order == sorted(order)
assert "uint64_t selectedActionType = 0;" in push
assert "unsigned char hid = hidden ? 1 : 0;" in push
assert push.index("r_msg2_main_raw5(") < push.index("r_last_main_ok()") \
    < push.index("r_last_main_sent()")
# No 4-arg helper is ever handed the 5-arg selector.
assert "r_msg2_main(receiver" not in S
assert "r_msg2_main_raw(receiver" not in S

# 3. Live orientation: fluid first, windowingConfiguration
#    second, portrait only as last resort; range-checked 1..4.
orient = fn("static int64_t sm_interface_orientation(",
            "// One stock-path top-affordance update")
assert orient.index('"switcherInterfaceOrientation"') \
    < orient.index('"windowingConfiguration"') \
    < orient.index('"interfaceOrientation"')
assert orient.count("o >= 1 && o <= 4") == 2
assert "return 1;" in orient

# 4. Live mask: floor base + bit25 (killing allowed) + bit3 iff
#    automatic stage creation; maximized swaps bit1 for bit2.
all_fn = fn("static SMControlsCounts sm_push_controls_all(",
            "// Per-app sizing sample")
assert '"isAutomaticStageCreationEnabled"' in all_fn
assert "uint64_t maskBase = 0x5063ff2ULL | 0x2000000ULL |" in all_fn
assert "(autoStage ? 0x8ULL : 0)" in all_fn
mask_off = 0x5063FF2 | 0x2000000
assert mask_off == 0x7063FF2 and mask_off | 0x8 == 0x7063FFA
assert (mask_off & ~0x2) | 0x4 == 0x7063FF4
assert (mask_off | 0x8) & ~0x2 | 0x4 == 0x7063FFC
assert 'sm_call(overlay, "isMaximized")' in all_fn
assert "mask = (mask & ~0x2ULL) | 0x4ULL;" in all_fn

# 5. Style 2/3 gate: stock layout only, anything else counted
#    and skipped before any push; no forced layout, no mask
#    poke, no separate layout update, no SWK forcing.
assert "(stock.style == 2 || stock.style == 3)" in all_fn
assert '"windowControlsLayoutForLiveContentOverlay:"' in all_fn
gate = all_fn.index("if (!haveLayout)")
assert gate < all_fn.index("c.styleBad++") \
    < all_fn.index("continue;", gate)
assert all_fn.index("c.styleBad++") < all_fn.index(
    "sm_push_top_affordance(receiver, mask")
for gone in ("{3, 1, {10, 8}}", "updateWindowControlsLayout:",
             "setAutoHideAffordance:", "remote_write(topVC + 0x3f8",
             "sm_set_double(cv", 'r_msg2_main(cv, "setHidden:"'):
    assert gone not in S, gone
# setHidden: on topVC is an assertion failure; the only
# occurrences left are the legacy unswap selector strings.
assert 'r_msg2_main(topVC, "setHidden:"' not in S
assert "never call it" in all_fn

# 6. Receiver fallback, nub clearing only when showing,
#    setAutoHides:NO kept, readback verifies mask+hidden.
assert "if (r_is_objc_ptr(topVC) && r_responds(topVC, sel))" in all_fn
assert "else if (r_is_objc_ptr(decorated) && r_responds(decorated, sel))" \
    in all_fn
assert "if (!receiver) { c.noReceiver++; continue; }" in all_fn
assert 'if (show && r_is_objc_ptr(decorated)' in all_fn
assert 'r_msg2_main(topVC, "setAutoHides:", 0, 0, 0, 0);' in all_fn
assert "remote_read(topVC + 0x440, &hid, 1);" in all_fn
assert "if (hid == 0 && afterMask == mask) c.shown++;" in all_fn

# 7. Conditional pre-zero: only when current mask+orientation
#    already equal the target (or readback failed), then the
#    full push proceeds regardless; failure is logged, not
#    retried in-loop.
assert "remote_read(topVC + 0x3f8, &curMask, sizeof(curMask))" in all_fn
assert "remote_read(topVC + 0x400, &curOrient, sizeof(curOrient))" in all_fn
assert "(curMask == mask && curOrient == c.orientation)" in all_fn
pre = all_fn.index("sm_push_top_affordance(receiver, 0, layout, true,")
full = all_fn.index("sm_push_top_affordance(receiver, mask, layout, false,")
assert pre < full
assert "not retrying in-loop" in all_fn

# 8. Restore: options=0/hidden=YES with the live layout
#    preserved from +0x448, pushed before any unswap; legacy
#    unswaps all kept.
restore_branch = all_fn[all_fn.index("if (!show) {"):]
assert "sm_push_top_affordance(receiver, 0, layout, true," in restore_branch
assert "remote_read(topVC + 0x448, &layout," in all_fn
restore = fn("static void sm_restore_controls(",
             "// iPhone-optimized windowing configuration")
assert restore.index("sm_push_controls_all(false)") \
    < restore.index("sm_unswap_imp")
for key in ("controlsPlacementImp", "controlsMaskImp",
            "controlsSetHiddenImp", "controlsSetHiddenReasonImp",
            "controlsSetAutoHidesImp"):
    assert f'"{key}"' in restore, key
apply_fn = fn("static void sm_apply_controls(",
              "static void sm_restore_controls(")
assert '"controlsPlacementImp"' in apply_fn
assert "sm_push_controls_all(true)" in apply_fn
assert "controls verdict:" in apply_fn and "mask=0x%llx" in apply_fn

# 9. sizingPolicy: owner guard on both target and donor, donor
#    is selectedActionType... (never the legacy mask method),
#    saved under sizingPolicyImp, verdict compares IMPs.
owned = fn("static uint64_t sm_method_owned(",
           "#define SM_SIZING_SEL")
assert '"class_getSuperclass"' in owned
assert "superMethod == method" in owned
assert "refusing swap" in owned
sizing = fn("static bool sm_apply_sizing_policy(",
            "static void sm_restore_sizing_policy(")
assert 'sm_method_owned("SBApplication", SM_SIZING_SEL)' in sizing
assert '"selectedActionTypeForLeafAppLayout:"' in sizing
assert "topAffordanceOptionsMaskForLeafAppLayout:" not in sizing
assert 'sm_swap_imp(state, "sizingPolicyImp", method, donor)' in sizing
assert "now==donor" in sizing
sel_sizing = ("preferredSizingPolicyForSwitcherWindowManagementContext:"
              "displayIdentity:contentOrientation:containerOrientation:")
assert len(sel_sizing) == 112 and sel_sizing.count(":") == 4
for piece in ('"preferredSizingPolicyForSwitcherWindowManagementContext:"',
              '"displayIdentity:contentOrientation:containerOrientation:"'):
    assert piece in S, piece
restore_sizing = fn("static void sm_restore_sizing_policy(",
                    "// SBWindowControlsLayout")
assert 'sm_unswap_imp(state, "sizingPolicyImp",' in restore_sizing
assert 'sm_method_owned("SBApplication", SM_SIZING_SEL)' in restore_sizing

# 10. Call sites: sizing applied pre-regeneration before
#     controls, partial (not folded into ok/rollback);
#     restored next to controls restore; sample logged after
#     the post-regen controls re-apply.
assert S.count("sm_apply_sizing_policy(state);") == 1
assert "ok = sm_apply_sizing_policy" not in S
assert "ok &&= sm_apply_sizing_policy" not in S
stage36 = S[S.index("sm_apply_orientation(state, !already);"):]
assert stage36.index("sm_apply_sizing_policy(state);") \
    < stage36.index("sm_apply_controls(state);") \
    < stage36.index("sm_regenerate_context();")
assert "sm_restore_controls(state);\n    sm_restore_sizing_policy(state);" in S
sample = fn("static int64_t sm_sizing_sample(",
            "static void sm_apply_controls(")
assert '"_preferredSizingPolicyForContentOrientation:containerOrientation:"' \
    in sample
assert "return -1;" in sample
post = S[S.index("sm_apply_phone_geometry(state, false);"):]
assert post.index("sm_apply_controls(state);") \
    < post.index("sm_sizing_sample()") \
    < post.index("sm_apply_phone_configuration();")

# 11. Donor bytes in the DSC extract, when present: read-only
#     Mach-O segment walk (nothing executed). Expected
#     mov x0,#0; ret at both 0x224a8acbc (donor) and
#     0x224a8acc4 (rejected mask donor).
extract = ROOT.parent / "analysis/bin/SpringBoard"
if extract.exists():
    data = extract.read_bytes()
    magic, = struct.unpack_from("<I", data, 0)
    assert magic == 0xFEEDFACF, hex(magic)  # MH_MAGIC_64
    ncmds, = struct.unpack_from("<I", data, 16)
    off = 32  # mach_header_64
    segments = []
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x19:  # LC_SEGMENT_64
            vmaddr, vmsize, fileoff = struct.unpack_from(
                "<QQQ", data, off + 24)
            segments.append((vmaddr, vmsize, fileoff))
        off += cmdsize

    def words_at(va, count=2):
        for vmaddr, vmsize, fileoff in segments:
            if vmaddr <= va < vmaddr + vmsize:
                pos = fileoff + (va - vmaddr)
                return struct.unpack_from("<%dI" % count, data, pos)
        raise AssertionError("VA %#x not in any segment" % va)

    assert words_at(0x224A8ACBC) == (0xD2800000, 0xD65F03C0)
    assert words_at(0x224A8ACC4) == (0xD2800000, 0xD65F03C0)
    print("donor bytes verified in DSC extract: "
          "0x224a8acbc = d2800000 d65f03c0 (mov x0,#0; ret)")
else:
    print("DSC extract absent; donor byte check skipped")

# 12. Crude balance sanity.
assert S.count("{") == S.count("}")
assert S.count("(") == S.count(")")

print("mt controls ok")
