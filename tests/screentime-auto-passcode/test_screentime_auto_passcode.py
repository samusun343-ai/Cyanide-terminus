#!/usr/bin/env python3
import pathlib
ROOT = pathlib.Path(__file__).resolve().parents[2]
ST = (ROOT / "Cyanide/tweaks/sb_internal_settings.m").read_text()
STH = (ROOT / "Cyanide/tweaks/sb_internal_settings.h").read_text()
SVC = (ROOT / "Cyanide/SettingsViewController.m").read_text()

# Auto search lives on the change/clear path, not on verify:
# 0000-9999 via %04d + verifyPIN, stops on unknown/lockout answers.
assert "st_auto_find_current_pin" in ST
assert '"%04d"' in ST
assert "i < 10000" in ST
assert "Auto passcode search found current " in ST
assert "st_contains_ci(err, \"timeout\")" in ST
assert "st_contains_ci(err, \"lockout\")" in ST

# Change and clear both fall back to the auto search when no
# current PIN was entered, and report the found PIN to the caller.
change = ST[ST.index("bool sb_screentime_change_passcode_in_session"):]
change = change[:change.index("bool sb_screentime_clear_passcode_in_session")]
assert "st_auto_find_current_pin" in change
assert "foundPinOut" in change
clear = ST[ST.index("bool sb_screentime_clear_passcode_in_session"):]
clear = clear[:clear.index("bool sb_screentime_set_enabled_in_session")]
assert "st_auto_find_current_pin" in clear
assert "foundPinOut" in clear
assert "no Screen Time passcode is set; nothing to clear" in clear

# Header documents the new foundPinOut contract; verify-only
# stored-passcode behaviour is untouched.
assert "foundPinOut" in STH
assert "sb_screentime_read_stored_passcode_in_session" in STH

# UI: Change fixes the new passcode at 2009, Clear/Change need no
# entered current PIN, and the found number is shown as a result.
# Verify keeps its one-entered-check prompt (currentWellFormed).
assert 'newPin:@"2009"' in SVC
assert '"2009"' in SVC
assert "g_st_auto_result" in SVC
assert "auto-found" in SVC
assert "Change Screen Time Passcode to 2009 (auto 0000-9999)" in SVC
assert 'currentPin:nil newPin:@"2009"' in SVC
assert "currentWellFormed" in SVC
assert 'sb_screentime_change_passcode_in_session(' in SVC
assert 'sb_screentime_clear_passcode_in_session(' in SVC
# Phase 2: the search must not burn daemon attempts. Offline
# legacy PBKDF2 match first; otherwise the PIN attempt counter
# (UserDefaults store) is reset+verified before any verifyPIN:,
# re-reset after every mismatch, and the search REFUSES to run
# when a reset cannot be verified.
assert "st_legacy_find_pin_offline" in ST
assert "st_pbkdf2_hmac_sha1" in ST
assert "st_hmac_sha1" in ST
assert "st_attempts_scan_and_clean" in ST
assert "st_attempts_clean_known" in ST
assert "UserDefaultsPINAuthenticationAttemptsStore" in ST
assert "REFUSED without burning " in ST
assert "attempt counter is reset to zero and verified" in ST
auto = ST[ST.index("static int st_auto_find_current_pin"):]
auto = auto[:auto.index("// === st-phase2-end ===")]
# Offline and counter-reset phases run BEFORE the verify loop;
# the loop itself re-resets after each mismatch.
assert auto.index("st_legacy_find_pin_offline(") < auto.index("st_verify_pin(settings, candidate")
assert auto.index("st_attempts_scan_and_clean(") < auto.index("st_verify_pin(settings, candidate")
assert "st_attempts_clean_known() != 1" in auto
assert "wrong tries count toward" not in ST
assert "Wrong tries count toward the daemon attempt limit" not in SVC
assert "daemon PIN attempt counter is reset to zero and re-verified" in SVC

# Direct-read fixes: r_dlsym_call resolves names host-side in the
# host app's loaded images, so Security/sqlite3 symbols measured
# "missing". Resolution is now explicit host dlopen+dlsym with
# call-by-address (DSC addresses are process-independent), the
# keychain probe actually calls SecItemCopyMatching, the sqlite
# schema probe actually opens the store, and the store file's
# size/header magic is logged (plain SQLite vs encrypted store).
assert "st_host_sym" in ST
assert "do_remote_call_stable_addr" in ST
assert '"SecItemCopyMatching"' in ST
assert "st_call_addr(secSym" in ST
assert "sqlite3_open_v2" in ST
assert "dataWithContentsOfMappedFile:" in ST
assert "store file %s size=%llu " in ST

# Arg-count audit (CI 4ce3dcc failed with "too many arguments,
# expected 10, have 11" on two sqlite3_prepare_v2 calls):
# every r_dlsym_call / st_call_addr site takes exactly 10 args.
import re as _re
def _argcount(src, start):
    depth = commas = i = 0
    instr = esc = False
    i = start
    while i < len(src):
        c = src[i]
        if instr:
            if esc: esc = False
            elif c == "\\": esc = True
            elif c == '"': instr = False
        else:
            if c == '"': instr = True
            elif c == "(": depth += 1
            elif c == ")":
                depth -= 1
                if depth == 0: break
            elif c == "," and depth == 1: commas += 1
        i += 1
    return commas + 1
for _fn in ("st_call_addr", "r_dlsym_call"):
    for _m in _re.finditer(_re.escape(_fn) + r"\s*\(", ST):
        _ls = ST.rfind("\n", 0, _m.start()) + 1
        _line = ST[_ls:_m.start()]
        if "static" in _line or _line.strip().startswith("//"):
            continue
        assert _argcount(ST, ST.index("(", _m.start())) == 10, _fn

# Dynamic store resolution: the probe runs once per process from
# the state read (not only on change/clear), recurses under
# Application Support, and enumerates AppGroup containers dir by
# dir. The recorded full path + magic line is the device answer.
assert "st_probe_recursive" in ST
assert "st_record_store_file" in ST
assert "/var/mobile/Containers/Shared/AppGroup" in ST
read_state = ST[ST.index("bool sb_screentime_read_state_in_session"):]
read_state = read_state[:read_state.index("st_dlopen_core();")]
assert "st_coredata_probe_log();" in read_state
assert "static bool probed = false;" in ST

print("screentime auto passcode ok")
