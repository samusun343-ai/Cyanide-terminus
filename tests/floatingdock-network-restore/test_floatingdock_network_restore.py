#!/usr/bin/env python3
"""Static checks: overnight items 3 (FloatingDock) + 4 (Network SA).

Confirmed 24A446 names only: recentsEnabled is writable on
SBFloatingDockSuggestionsModel; maxSuggestions and the
isAppLibrarySupported/isAppLibraryAllowed gates are readonly
(diag-read only, never written).
"""
import pathlib

ROOT = pathlib.Path(__file__).resolve().parents[2]
FD = (ROOT / "Cyanide/tweaks/floatingdock.m").read_text()
NET = (ROOT / "Cyanide/tweaks/network_tweak.m").read_text()

# --- FloatingDock: recentsEnabled write/restore with original capture ---
assert '"recentsEnabled"' in FD and '"setRecentsEnabled:"' in FD
# capture once, before forcing on; retry must not capture forced value
assert "if (gFloatingDockOrigRecentsEnabled < 0)" in FD
assert 'r_msg2_main(suggestionsModel, "setRecentsEnabled:", 1, 0, 0, 0)' in FD
# restore writes the captured original back, read back to verify
assert "gFloatingDockOrigRecentsEnabled, 0, 0, 0" in FD
assert "restore recentsEnabled=%d" in FD
# readonly maxSuggestions is never written
assert "setMaxSuggestions" not in FD

# --- FloatingDock: readonly gate diag ---
assert '"isAppLibrarySupported"' in FD and '"isAppLibraryAllowed"' in FD
assert "floatingdock_log_app_library_gates(scene)" in FD
for setter in ("setAppLibrarySupported", "setIsAppLibrarySupported",
               "setAppLibraryAllowed", "setIsAppLibraryAllowed"):
    assert setter not in FD, setter

# --- FloatingDock: appLibraryEnabled + pod capture/restore ---
assert "if (gFloatingDockOrigAppLibraryEnabled < 0)" in FD
assert "restore appLibraryEnabled=%d" in FD
assert '"isLibraryPodIconEnabled"' in FD  # confirmed pod getter
assert "if (gFloatingDockOrigLibraryPodEnabled < 0" in FD
assert "restore libraryPodIconEnabled=%d" in FD
assert '"setLibraryPodIconVisible:"' in FD
# originals persist in the session record and are recovered; absent = -1
for key in ("origRecentsEnabled", "origAppLibraryEnabled",
            "origLibraryPodEnabled"):
    assert FD.count(key) >= 2, key  # save + recover
assert "floatingdock_restore_originals(reusableControllerHint)" in FD
assert "originalsRestored" in FD

# --- FloatingDock: dead names removed, overlay receiver fixed ---
assert "createModalLibraryControllerForWindowScene:withLibraryViewController:" not in FD
assert 'r_responds(iconController, "createModalLibraryControllerForWindowScene:")' not in FD
assert 'r_responds(homeScreenController, "createModalLibraryControllerForWindowScene:")' in FD
assert 'r_responds(iconController, "overlayLibraryViewController")' not in FD
assert 'r_responds(homeScreenController, "overlayLibraryViewController")' in FD

# --- Network: 5G SA original save (-1 unreadable) and restore ---
assert "net_ct_obj_bool(supSA)" in NET
assert 'if (!obj || !r_responds(obj, "boolValue")) return -1;' in NET
assert '@"sa": @(sa)' in NET  # saved in NetworkOriginalDataModes
# restore only a present, readable original; verdict includes SA
assert 'int saOrig = orig[@"sa"] ? [orig[@"sa"] intValue] : -1;' in NET
assert "if (saOrig >= 0)" in NET
assert '"setSupports5GStandalone:enabled:"' in NET
assert "datamode-restore verdict sa=%d saOk=%d" in NET
assert "return a && b && c && e;" in NET
# absent low/save/smart keys are not written as false
assert 'if (orig[@"low"] && [orig[@"low"] intValue] >= 0)' in NET

print("floatingdock/network restore ok")
