# Queue / UI / target rewire

Branch `queue-ui-rewire`. The exploit (Terminus/KRW/RemoteCall internals)
is untouched; this only rewires how tweaks are queued, configured and
targeted.

## Why Terminus ran without the queue

Three separate bypasses, all in the non-exploit layer:

1. **Right-away auto-commit.** `InstallRightAway` defaults to YES
   (inherited from upstream Cyanide). With saved/parked kernel access,
   `MainTabBarController.queueDidEnqueue:` committed every enqueue at
   once, so Activate never visibly entered the queue and each tweak got
   its own run. On Terminus that run is the expensive step.
   Fix: `settings_install_right_away_allowed()` is always NO on Terminus
   targets. Changes stay queued; one explicit commit applies the whole
   queue with one Terminus run. Explicit **Apply Now** on a package page
   still works, and pre-Terminus behaviour is unchanged.
2. **Custom tweaks had no package.** ShyLabels, CozyBadges and Stage
   Manager lived only in Settings as master toggles / immediate-run
   buttons, so they could never enter the Installer queue at all.
   Fix: they are now `PackageInstallKindToggle` packages
   (`com.darksword.shylabels`, `com.darksword.cozybadges`,
   `com.darksword.stage-manager`) with `settingsSection` pointing at
   their existing Settings sections, exactly like Mascot/SB Internal.
   Their Settings sections are configuration only (master toggles
   removed; Stage Manager mode/Slide Over selection only marks the
   package apply-pending). SB Internal's duplicate master toggle is gone
   too.
3. **Stage Manager rode along on every run.** With the persistent flag
   on, `runStageManagerEnable` was true for *any* pending run, including
   runs scoped to another tweak, forcing SpringBoard/Terminus work.
   Fix: it uses `settings_enabled_tweak_should_run(...)` like every
   other package tweak, records applied state, and Full Screen mode
   committed while applied restores the originals.

Configuration edits for these tweaks (and Mascot/SB Internal) now mark
the package apply-pending via
`settings_note_package_configuration_changed`, so they show up in the
queue when no session is live; live-apply with an open session marks
them applied again on success.

## Targets beyond SpringBoard

`settings_process_tool_async(processName, tag, work, completion)` is the
generic form of `settings_springboard_tool_async`: the work block runs
with the RemoteCall session pointed at the named process, so `r_*`
helpers act there. SpringBoard delegates to the existing path.

Honest limit: on Terminus the Duo session is SpringBoard-only, and the
exploit layer is out of scope here, so a non-SpringBoard target on
Terminus fails cleanly with an explanation instead of silently running
in SpringBoard. Pre-Terminus, the generic path uses
`init_remote_call(process)` and refuses to clobber a live SpringBoard
session. Wiring a specific daemon/app tweak to this entry point is the
next step once its target process and selectors are verified against
the IPSW; candidates already identified in-tree are CommCenter (via
CoreTelephony), Preferences (Settings pages) and ScreenTimeAgent,
which today are reached indirectly through SpringBoard as broker.

One-shot tools remain manual tools, matching upstream's rule that
one-shot tweaks are not queued packages. Network, Screen Time and
Control Center are now `PackageInstallKindDirectTool` entries (like
upstream's CarPlay without Siri / Location Simulator): visible in the
Installer, "Open Controls" opens their Settings section, never queued.
XPC probes, Trash Ghost and Test Recipes stay Settings-only diagnostics.
Their buttons are explicit actions; they do not fire on toggle/config
edits.

## Analysis target

iPhone 17e = `iPhone18,5`, board `v159ap`, iOS 27.0.1 build `24A446`,
`iPhone18,5_27.0.1_24A446_Restore.ipsw`
(12,479,913,333 bytes, SHA-256
`defadf7bede8ff1de677c97cad34708d17e9124e77cbb4e26d259d714f147feb`,
unsigned). `BuildManifest.plist` confirms
`SupportedProductTypes = [iPhone18,5]`, `ProductVersion 27.0.1`;
kernelcache is `kernelcache.release.v159`.

## Verification

`tests/queue-ui-rewire/test_queue_ui_rewire.py` (static). No device
build/run was done for this branch; that still needs a Mac/Xcode build
and an on-device queue commit on iPhone 17e / 27.0.1.
