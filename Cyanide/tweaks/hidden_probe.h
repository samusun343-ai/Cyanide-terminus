//
//  hidden_probe.h
//  Cyanide
//
//  Hidden modes gate probe (read-only, SpringBoard session).
//  The 24A446 FeatureFlags plists (619 domains, 4,550 flags) are
//  all default-on (FeatureComplete / Enabled=true), so hidden
//  features on iPhone18,5 are not held back by feature flags.
//  The gates that actually decide are capability, eligibility,
//  internal install and entitlement. This probe reads the current
//  SpringBoard-side gate values in one scoped run so a single
//  vphone test discriminates which gate is closed, instead of
//  guessing. It changes nothing.
//
//  Selectors are real 24A446 SpringBoard strings/headers:
//  SBPlatformController isInternalInstall (header),
//  SBCaptureHardwareButton deviceSupportsCaptureButton /
//  isCaptureFeatureEnabled (class methods in the binary).
//  Anything that does not respond is logged as responds=0, never
//  silently treated as false.
//

#ifndef hidden_probe_h
#define hidden_probe_h

#import <stdbool.h>

// Logs one [HIDDENPROBE] line per gate plus a verdict summary.
bool hidden_probe_in_session(void);

#endif /* hidden_probe_h */
