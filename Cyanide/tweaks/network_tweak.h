//
//  network_tweak.h
//  Cyanide
//
//  Network speed-limit / communication optimization (SpringBoard
//  session). Routes and evidence: sweep/audit-mg-capability-network.md
//  in the analysis sandbox. Summary of the 24A446 facts:
//   - kernelcache has sysctl components "ttl" (net.inet.ip.ttl) and
//     "hlim" (net.inet6.ip6.hlim); TCP buffer/ack/fastopen/PMTU
//     components likewise. Write permission from SpringBoard is
//     unverified: errno and readback are logged per key, never
//     assumed.
//   - SpringBoard links CoreTelephony and SBTelephonyManager holds
//     a coreTelephonyClient, so data modes / 5G Standalone /
//     tethering status go through SpringBoard as broker to
//     CommCenter. Entitlement acceptance is unverified and the
//     error object is logged.
//  Originals are saved in Cyanide defaults before any write and
//  Restore puts them back. Nothing here claims carrier throttling
//  is removed; only measured carrier behaviour decides that.
//

#ifndef network_tweak_h
#define network_tweak_h

#import <stdbool.h>

typedef enum {
    NetworkActionProbe = 0,        // read-only: sysctls + data modes + tethering
    NetworkActionTTL63,            // user-requested TTL/hlim 63
    NetworkActionTTL65,            // TTL/hlim 65 (forwarded packets arrive 64)
    NetworkActionTTLRestore,       // restore saved original TTL/hlim
    NetworkActionFull5G,           // Low/Save off, Smart off (5G On), 5G SA on
    NetworkActionDataModeRestore,  // restore saved data modes / 5G SA
    NetworkActionTCPTuning,        // buffers, delayed_ack, fastopen, PMTU
    NetworkActionTCPRestore,       // restore saved sysctls
} NetworkAction;

// Runs in the established SpringBoard session. Logs [NETWORK] lines
// plus a verdict summary. Returns true only when every requested
// write read back as intended (probe: true when reads completed).
bool network_tweak_in_session(NetworkAction action);

#endif /* network_tweak_h */
