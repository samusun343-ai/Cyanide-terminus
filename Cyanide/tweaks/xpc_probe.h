//
//  xpc_probe.h
//  Cyanide
//
//  Daemon XPC reachability probe (sweep round 2). The process
//  reachability audit (sweep/audit-process-reachability.md) left 24
//  conditional items whose missing piece is mostly one question:
//  does a connection from inside SpringBoard (audit token =
//  SpringBoard) reach the daemon at all? This probe answers that
//  one question per service, read-only: it opens an
//  NSXPCConnection to the mach service, resumes it, and judges by
//  processIdentifier becoming non-zero -- the same verdict method
//  the SB Internal proper route uses, because a fire-and-forget
//  proxy "send" succeeds even when no daemon exists. No message
//  is sent and nothing is changed; connecting may launch an
//  on-demand daemon, which is the point of the probe.
//
//  pid > 0 means the transport connection was accepted. Services
//  that check entitlement on the first message are still
//  undecided after this probe; that limit is stated in the log
//  and the UI, never silently upgraded to "works".
//
//  Service names are the real MachServices from the 24A446
//  LaunchDaemons plists (687 extracted). Two controls bracket the
//  table: com.apple.internal.prototyped (known absent, pid must
//  stay 0) and com.apple.ScreenTimeAgent.private (SpringBoard
//  holds the entitlement; separate lane owns Screen Time itself,
//  this is only the positive control).
//

#ifndef xpc_probe_h
#define xpc_probe_h

#import <stdbool.h>

// Run the whole probe table inside a SpringBoard session.
// Logs one [XPCPROBE] line per service plus a verdict summary.
bool xpc_probe_in_session(void);

// Developer Mode daemon probe: the five LimitLoadToDeveloperMode /
// DeveloperModeLaunchDaemons jobs (axAudit, gputools, instruments,
// sysmond, swiftuitraced). Connecting tells whether Developer Mode
// is already on in this environment (daemons loadable) or off
// (services never appear). Enabling Developer Mode itself is not
// claimed: no enablement route exists in the extracted 24A446
// material (Preferences only reads sf_isDeveloperModeEnabled),
// and the stock route needs a restart.
bool xpc_probe_developer_mode_in_session(void);

#endif /* xpc_probe_h */
