#!/usr/bin/env python3
import pathlib
ROOT = pathlib.Path(__file__).resolve().parents[2]
SM = (ROOT/"Cyanide/tweaks/stage_manager.m").read_text()
NET = (ROOT/"Cyanide/tweaks/network_tweak.m").read_text()
ST = (ROOT/"Cyanide/tweaks/sb_internal_settings.m").read_text()
SVC = (ROOT/"Cyanide/SettingsViewController.m").read_text()
# geometry: strip/dock subtracted, corner 20, min unified
assert "double stripW = 48, dockH = 72" in SM
assert '"switcherCornerRadius", 20' in SM
assert "usableW * 0.46" not in SM
# network: no downgrade/no-op writes, maxsockbuf cap
assert '"net.inet.tcp.fastopen", 1' not in NET
assert '"net.inet.tcp.path_mtu_discovery", 1' not in NET
assert '"net.inet.tcp.delayed_ack", 0' not in NET
assert "kern.ipc.maxsockbuf" in NET
assert "ok = a && b && c && e" in NET
assert "Set Own TTL" in SVC and "(Tethering)" not in SVC
# screentime: domain/code, unknown on error, PIN form check
assert 'r_responds(error, "domain")' in ST
assert "if (ret == 0 && errorOut && errorOut[0]) return -1;" in ST
assert "currentWellFormed" in SVC
print("iphone tuning ok")
