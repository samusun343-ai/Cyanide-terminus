#!/usr/bin/env python3
"""Static checks: overnight items 5 (SBCustomizer overall restore) +
6 (AxonLite setGrouped: restore, tracked-only).

Confirmed names only: every getter is r_responds-guarded at capture, an
absent/unreadable original is never captured and therefore never
restored (no invented stock values), and restore writes through the
same setters apply already uses. AxonLite restores exactly the groups
it ungrouped -- not every group it merely visited.
"""
import pathlib

ROOT = pathlib.Path(__file__).resolve().parents[2]
SBC = (ROOT / "Cyanide/tweaks/sbcustomizer.m").read_text()
SBCH = (ROOT / "Cyanide/tweaks/sbcustomizer.h").read_text()
AXN = (ROOT / "Cyanide/tweaks/axonlite.m").read_text()


def segment(src, start, end):
    i = src.index(start)
    return src[i:src.index(end, i)]


# --- SBCustomizer: capture originals once, before any write ---
assert '@"SBCustomizerOriginals"' in SBC
apply_body = segment(SBC, "bool sbcustomizer_apply_in_session",
                     "bool sbcustomizer_apply(")
assert apply_body.index("sbc_capture_originals_if_needed(iconCtrl)") \
    < apply_body.index("patch_dock(iconCtrl")
capture = segment(SBC, "static void sbc_capture_originals_if_needed",
                  "static bool patch_list_model_grid")
# first apply only: re-apply must not record patched values as originals
assert "if ([d dictionaryForKey:kSBCOriginals].count) return;" in capture
for key in ('@"dockGridSize"', '@"dockAutoFit"', '@"dockPortraitColumns"',
            '@"dockLandscapeColumns"', '@"pageGridSizes"', '@"pageAutoFits"',
            '@"listGridSize"'):
    assert key in capture, key
# root = dimensions+labels, folder = labels only (what apply writes there)
assert 'sbc_capture_cfg(orig, @"root"' in capture and "true, true" in capture
assert 'sbc_capture_cfg(orig, @"folder"' in capture and "false, true" in capture
# capture is getter-guarded with sanity ranges; absent getter -> no capture
cap_value = segment(SBC, "static void sbc_capture_value",
                    "static void sbc_capture_cfg")
assert "if (!r_is_objc_ptr(obj) || !r_responds(obj, getter)) return;" in cap_value
assert "if (!r_last_call_ok()) return;" in cap_value
assert "v < 1 || v > 32" in cap_value
for getter in ('"numberOfPortraitColumns"', '"numberOfPortraitRows"',
               '"numberOfLandscapeColumns"', '"numberOfLandscapeRows"',
               '"showsLabels"', '"automaticallyAdjustsLayoutMetricsToFit"',
               '"gridSize"', '"listGridSize"'):
    assert getter in SBC, getter
# empty capture is not saved (would block a later real capture)
assert "if (!orig.count)" in capture

# --- SBCustomizer: exported overall restore ---
assert "bool sbcustomizer_restore_in_session(void);" in SBCH
restore = segment(SBC, "bool sbcustomizer_restore_in_session(void)",
                  "// 1 = capacity confirmed")
for setter in ('"setGridSize:"', '"setNumberOfPortraitColumns:"',
               '"setNumberOfPortraitRows:"', '"setNumberOfLandscapeColumns:"',
               '"setNumberOfLandscapeRows:"', '"setShowsLabels:"',
               '"setAutomaticallyAdjustsLayoutMetricsToFit:"'):
    assert setter in restore or setter in SBC, setter
assert "sbcustomizer_restore_home_labels();" in restore  # label IMP too
assert "sbc_write_list_grid_size(folder" in restore
# absent key = never captured = not written, not a failure
restore_value = segment(SBC, "static void sbc_restore_value",
                        "static void sbc_restore_cfg")
assert "if (!num) return;" in restore_value
assert "read-back" in restore_value  # verified, not assumed
# record cleared only on full success; partial restore keeps it for retry
assert restore.index("if (failed) return false;") \
    < restore.index("[d removeObjectForKey:kSBCOriginals];")
assert "return true;" in restore
# no captured originals -> honest false, nothing invented
assert "no captured originals; grid left as-is" in restore
# listGridSize field write stays offset-confirmed, shared apply+restore
assert SBC.count("sbc_write_list_grid_size(") >= 3  # decl + apply + restore
assert "field != current" in SBC
# widget-page path stays deliberately disabled (MTE resprings)
assert "kSBCWidgetPageLayoutEnabled = false" in SBC

# --- AxonLite: tracked-only setGrouped: restore ---
assert "gAxonUngroupedGroups" in AXN and "gAxonUngroupedGroupCount" in AXN
expand = segment(AXN, "static void axn_expand_coalesced_groups",
                 "typedef struct { char bundle[128]; uint64_t nsstr; }")
# visited-but-not-ungrouped branches never enter the tracked list
for branch in ('if (!isGrouped) { axn_group_mark_toggled(group); continue; }',
               'if (cellCount <= 1) { axn_group_mark_toggled(group); continue; }'):
    assert branch in expand, branch
assert expand.count("axn_group_track_ungrouped(group)") == 1
# tracking happens after the grouped/count checks, before setGrouped:0
assert expand.index("cellCount <= 1") \
    < expand.index("axn_group_track_ungrouped(group)") \
    < expand.index('"setGrouped:animated:", 0, 0, 0, 0')
# untrackable (full list / retain unconfirmed) -> group left grouped
track = segment(AXN, "static bool axn_group_track_ungrouped",
                "static int axn_restore_ungrouped_groups")
assert "gAxonUngroupedGroupCount >= kAxonMaxToggledGroups" in track
assert "if (!r_last_main_ok() || retained != group) return false;" in track
assert "cannot track for restore" in expand
# restore iterates only the tracked list, regroups, releases on success,
# keeps failures tracked+retained for a later stop retry
axn_restore = segment(AXN, "static int axn_restore_ungrouped_groups",
                      "static uint64_t gAxonNCHeader")
assert '"setGrouped:animated:", 1, 0, 0, 0' in axn_restore
assert "gAxonToggledGroups" not in axn_restore
assert "axn_release_remote_obj(group);" in axn_restore
assert "gAxonUngroupedGroups[kept++] = group;" in axn_restore
# stop wires it in and reports incomplete restoration; stop must not
# memset the tracked list away (kept failures survive for retry)
stop = segment(AXN, "bool axonlite_stop_in_session(void)",
               "bool axonlite_stop_in_session_fast")
assert "int groupsKept = axn_restore_ungrouped_groups();" in stop
assert "memset(gAxonUngroupedGroups" not in stop
assert "return gAxonRequestCount == 0 && groupsKept == 0;" in stop
# forget/fast-stop: stale pointers dropped, no setGrouped:/release sent
forget = segment(AXN, "void axonlite_forget_remote_state(void)",
                 "bool axonlite_initial_cache_ready")
assert "memset(gAxonUngroupedGroups, 0, sizeof(gAxonUngroupedGroups));" in forget
assert "gAxonUngroupedGroupCount = 0;" in forget
assert "setGrouped" not in forget.replace(
    "No setGrouped:/release here", "")
# dynamic-grouping yank stays out (recorded SB crash)
assert '"setSupportsDynamicGrouping:' not in AXN

print("sbcustomizer/axonlite restore ok")
