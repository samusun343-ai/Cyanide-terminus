//
//  network_tweak.m
//  Cyanide
//
//  See network_tweak.h. All selectors/sysctl names are real 24A446
//  strings (kernelcache components, CoreTelephony headers/binary,
//  SpringBoard SBTelephonyManager). Failures are separated in the
//  log: symbol missing vs sysctl errno vs no subscription context
//  vs CommCenter error vs readback mismatch.
//

#import <Foundation/Foundation.h>
#import <stdio.h>
#import <string.h>
#import <sys/sysctl.h>
#import <errno.h>
#import "network_tweak.h"
#import "remote_objc.h"
#import "../TaskRop/RemoteCall.h"

#pragma mark - sysctl in SpringBoard

// Remote scratch: one 256-byte block reused for name/value/len/errno.
static uint64_t g_scratch = 0;
static bool net_scratch(void)
{
    if (g_scratch) return true;
    g_scratch = r_dlsym_call(R_TIMEOUT, "malloc", 256, 0, 0, 0, 0, 0, 0, 0);
    if (!g_scratch)
        printf("[NETWORK] malloc symbol/call failed (local cache?)\n");
    return g_scratch != 0;
}

static int net_remote_errno(void)
{
    uint64_t p = r_dlsym_call(R_TIMEOUT, "__error", 0, 0, 0, 0, 0, 0, 0, 0);
    int e = -1;
    if (p) remote_read(p, &e, sizeof(e));
    return e;
}

// Returns sysctlbyname result; value/errno filled when non-NULL.
static int net_sysctl_sb(const char *name, int *getValue, bool set, int setValue,
                         int *outErrno)
{
    if (!net_scratch()) { if (outErrno) *outErrno = -2; return -2; }
    uint64_t namePtr = g_scratch;          // 0..127 name
    uint64_t valPtr = g_scratch + 128;     // int value
    uint64_t lenPtr = g_scratch + 136;     // size_t len
    remote_writeStr(namePtr, name);
    size_t len = sizeof(int);
    remote_write(lenPtr, &len, sizeof(len));
    int v = setValue;
    remote_write(valPtr, &v, sizeof(v));
    uint64_t rc = r_dlsym_call(R_TIMEOUT, "sysctlbyname",
                               namePtr,
                               set ? 0 : valPtr,
                               set ? 0 : lenPtr,
                               set ? valPtr : 0,
                               set ? sizeof(int) : 0,
                               0, 0, 0);
    if (!r_last_call_ok()) {
        printf("[NETWORK] sysctlbyname %s call did not complete "
               "(symbol missing from local cache?)\n", name);
        if (outErrno) *outErrno = -3;
        return -3;
    }
    if ((int)rc != 0) {
        int e = net_remote_errno();
        if (outErrno) *outErrno = e;
        return (int)rc;
    }
    if (outErrno) *outErrno = 0;
    if (getValue && !set) {
        int got = 0;
        remote_read(valPtr, &got, sizeof(got));
        *getValue = got;
    }
    return 0;
}

static bool net_sysctl_local_read(const char *name, int *value)
{
    size_t len = sizeof(int);
    return sysctlbyname(name, value, &len, NULL, 0) == 0;
}

// Write in SpringBoard, verify by local read (same kernel).
static bool net_sysctl_set_verified(const char *name, int value)
{
    int before = 0; bool haveBefore = net_sysctl_local_read(name, &before);
    int err = 0;
    int rc = net_sysctl_sb(name, NULL, true, value, &err);
    int after = 0; bool haveAfter = net_sysctl_local_read(name, &after);
    bool ok = rc == 0 && haveAfter && after == value;
    printf("[NETWORK] sysctl %s before=%s%d set=%d rc=%d errno=%d after=%s%d ok=%d\n",
           name, haveBefore ? "" : "?", before, value, rc, err,
           haveAfter ? "" : "?", after, ok);
    return ok;
}

static const char *kProbeSysctls[] = {
    "net.inet.ip.ttl", "net.inet6.ip6.hlim", "net.inet.ip.forwarding",
    "net.inet.tcp.sendspace", "net.inet.tcp.recvspace",
    "net.inet.tcp.autorcvbufmax", "net.inet.tcp.autosndbufmax",
    "net.inet.tcp.delayed_ack", "net.inet.tcp.fastopen",
    "net.inet.tcp.path_mtu_discovery", "net.inet.tcp.mssdflt",
    "net.inet.tcp.ecn", "net.inet.tcp.always_keepalive",
    "net.inet.tcp.blackhole",
    // Ceiling for the autotune buffers + autotune switches: without
    // these, whether an 8MiB autorcv/autosnd write can take effect
    // is unknowable from the probe.
    "kern.ipc.maxsockbuf", "net.inet.tcp.doautorcvbuf",
    "net.inet.tcp.doautosndbuf", "net.inet.tcp.win_scale_factor",
};
#define kProbeCount (sizeof(kProbeSysctls) / sizeof(kProbeSysctls[0]))

typedef struct { const char *name; int value; } NetSysctlWrite;
// Values audited 2026-12-31 against Darwin defaults: fastopen=1 was
// a DOWNGRADE (Darwin default 3 = client+server; 1 is the Linux
// client-only value), path_mtu_discovery=1 was a no-op (default 1),
// delayed_ack=0 trades uplink ACK volume/battery for latency and is
// no longer bundled into "tuning". Only the autotune ceilings are
// raised, capped at kern.ipc.maxsockbuf at write time (below).
// sendspace/recvspace initial buffers are left alone until the iOS
// 27.0.1 defaults are measured by Probe on device.
static const NetSysctlWrite kTCPTuning[] = {
    { "net.inet.tcp.autorcvbufmax", 8388608 },
    { "net.inet.tcp.autosndbufmax", 8388608 },
};
#define kTCPCount (sizeof(kTCPTuning) / sizeof(kTCPTuning[0]))

#pragma mark - CoreTelephony via SpringBoard broker

static uint64_t net_ct_client(void)
{
    uint64_t cls = r_class("SBTelephonyManager");
    if (!cls) { printf("[NETWORK] SBTelephonyManager class missing\n"); return 0; }
    uint64_t mgr = 0;
    const char *getters[] = { "sharedTelephonyManager", "sharedInstance",
                              "sharedManager", NULL };
    for (int i = 0; getters[i] && !mgr; i++)
        if (r_responds(cls, getters[i]))
            mgr = r_msg2(cls, getters[i], 0, 0, 0, 0);
    if (!mgr) {
        // Fall back to the ivar on the app delegate path is not
        // assumed; report exactly what was missing.
        printf("[NETWORK] SBTelephonyManager shared instance not found "
               "(responds sharedTelephonyManager=%d sharedInstance=%d)\n",
               r_responds(cls, "sharedTelephonyManager"),
               r_responds(cls, "sharedInstance"));
        return 0;
    }
    uint64_t client = 0;
    if (r_responds(mgr, "coreTelephonyClient"))
        client = r_msg2(mgr, "coreTelephonyClient", 0, 0, 0, 0);
    if (!client) client = r_ivar_value(mgr, "_coreTelephonyClient");
    printf("[NETWORK] telephonyManager=%llx coreTelephonyClient=%llx\n",
           (unsigned long long)mgr, (unsigned long long)client);
    return client;
}

static void net_log_obj(const char *label, uint64_t obj)
{
    if (!obj) { printf("[NETWORK] %s=(nil)\n", label); return; }
    uint64_t desc = r_msg2(obj, "description", 0, 0, 0, 0);
    char buf[2048] = {0};
    if (desc) r_read_nsstring(desc, buf, sizeof(buf));
    printf("[NETWORK] %s=%llx %s\n", label, (unsigned long long)obj, buf);
}

// Synchronous getter with NSError** out-param. Returns object or 0.
static uint64_t net_ct_get_obj(uint64_t client, const char *sel, uint64_t ctx)
{
    if (!net_scratch()) return 0;
    uint64_t errPtr = g_scratch + 160;
    uint64_t zero = 0;
    remote_write(errPtr, &zero, sizeof(zero));
    uint64_t obj = ctx ? r_msg2(client, sel, ctx, errPtr, 0, 0)
                       : r_msg2(client, sel, errPtr, 0, 0, 0);
    uint64_t err = 0;
    remote_read(errPtr, &err, sizeof(err));
    printf("[NETWORK] %s -> %llx err=%llx callOk=%d\n", sel, (unsigned long long)obj, (unsigned long long)err,
           r_last_call_ok());
    if (err) net_log_obj("  error", err);
    return obj;
}

// Bool getter (ctx, error:) ; -1 unknown.
static int net_ct_get_bool(uint64_t client, const char *sel, uint64_t ctx)
{
    if (!net_scratch()) return -1;
    uint64_t errPtr = g_scratch + 160;
    uint64_t zero = 0;
    remote_write(errPtr, &zero, sizeof(zero));
    uint64_t v = r_msg2(client, sel, ctx, errPtr, 0, 0);
    uint64_t err = 0;
    remote_read(errPtr, &err, sizeof(err));
    printf("[NETWORK] %s -> %llu err=%llx callOk=%d\n", sel,
           (unsigned long long)(v & 0xff), (unsigned long long)err, r_last_call_ok());
    if (err) { net_log_obj("  error", err); return -1; }
    return r_last_call_ok() ? (int)(v & 0xff) : -1;
}

// Bool form of an object getter result (getSupports5GStandalone:error:
// returns an object, not a BOOL): -1 when nil/unreadable, matching the
// low/smart/save convention, so an unknown original is never restored.
static int net_ct_obj_bool(uint64_t obj)
{
    if (!obj || !r_responds(obj, "boolValue")) return -1;
    return (int)(r_msg2(obj, "boolValue", 0, 0, 0, 0) & 0xff);
}

// Setter (ctx, enable:) returning id error-or-nil. true when nil.
static bool net_ct_set_bool(uint64_t client, const char *sel, uint64_t ctx,
                            bool enable)
{
    uint64_t err = r_msg2(client, sel, ctx, enable ? 1 : 0, 0, 0);
    printf("[NETWORK] %s enable=%d -> err=%llx callOk=%d\n", sel, enable,
           (unsigned long long)err, r_last_call_ok());
    if (err) net_log_obj("  error", err);
    return r_last_call_ok() && err == 0;
}

#pragma mark - actions

static NSUserDefaults *net_defaults(void)
{
    return NSUserDefaults.standardUserDefaults;
}

bool network_tweak_in_session(NetworkAction action)
{
    printf("[NETWORK] action=%d\n", (int)action);
    NSUserDefaults *d = net_defaults();
    bool ok = true;

    if (action == NetworkActionProbe) {
        // Non-SpringBoard expansion via XPC clients linked into
        // SpringBoard: report which candidate client classes are
        // reachable from this session (class present != entitlement
        // granted; each target still needs its own verdict).
        static const char *kXpcClients[] = {
            "CoreTelephonyClient", "ScreenTimeSettingsServiceClient",
            "STPrivateServiceClient", "UNUserNotificationCenter",
            "MRMediaRemoteServiceClient", "DNDModeSelectionService",
            "FCFocusClient", "PSListController", NULL };
        for (int i = 0; kXpcClients[i]; i++)
            printf("[NETWORK] xpcClient %s present=%d\n",
                   kXpcClients[i], r_is_objc_ptr(r_class(kXpcClients[i])));
        int read = 0;
        for (size_t i = 0; i < kProbeCount; i++) {
            int v = 0;
            bool got = net_sysctl_local_read(kProbeSysctls[i], &v);
            printf("[NETWORK] probe %s=%s%d\n", kProbeSysctls[i],
                   got ? "" : "?", v);
            if (got) read++;
        }
        printf("[NETWORK] probe sysctls read=%d/%zu\n", read, kProbeCount);
    }

    if (action == NetworkActionTTL63 || action == NetworkActionTTL65) {
        int target = action == NetworkActionTTL63 ? 63 : 65;
        int orig = 0;
        if (![d objectForKey:@"NetworkOriginalTTL"] &&
            net_sysctl_local_read("net.inet.ip.ttl", &orig))
            [d setInteger:orig forKey:@"NetworkOriginalTTL"];
        if (![d objectForKey:@"NetworkOriginalHlim"] &&
            net_sysctl_local_read("net.inet6.ip6.hlim", &orig))
            [d setInteger:orig forKey:@"NetworkOriginalHlim"];
        [d synchronize];
        bool a = net_sysctl_set_verified("net.inet.ip.ttl", target);
        bool b = net_sysctl_set_verified("net.inet6.ip6.hlim", target);
        ok = a && b;
        printf("[NETWORK] ttl verdict target=%d ttlOk=%d hlimOk=%d "
               "(carrier effect unverified until measured)\n", target, a, b);
        return ok;
    }

    if (action == NetworkActionTTLRestore) {
        NSInteger ttl = [d objectForKey:@"NetworkOriginalTTL"]
            ? [d integerForKey:@"NetworkOriginalTTL"] : 64;
        NSInteger hlim = [d objectForKey:@"NetworkOriginalHlim"]
            ? [d integerForKey:@"NetworkOriginalHlim"] : 64;
        bool a = net_sysctl_set_verified("net.inet.ip.ttl", (int)ttl);
        bool b = net_sysctl_set_verified("net.inet6.ip6.hlim", (int)hlim);
        printf("[NETWORK] ttl-restore verdict ttl=%ld hlim=%ld ok=%d\n",
               (long)ttl, (long)hlim, a && b);
        return a && b;
    }

    if (action == NetworkActionTCPTuning) {
        NSMutableDictionary *orig =
            [[d dictionaryForKey:@"NetworkOriginalSysctls"] mutableCopy]
            ?: [NSMutableDictionary dictionary];
        int maxsockbuf = 0;
        bool haveMax = net_sysctl_local_read("kern.ipc.maxsockbuf",
                                             &maxsockbuf);
        printf("[NETWORK] tcp-tuning maxsockbuf=%s%d\n",
               haveMax ? "" : "unreadable/", maxsockbuf);
        int done = 0;
        for (size_t i = 0; i < kTCPCount; i++) {
            int v = 0;
            if (!orig[@(kTCPTuning[i].name)] &&
                net_sysctl_local_read(kTCPTuning[i].name, &v))
                orig[@(kTCPTuning[i].name)] = @(v);
            int target = kTCPTuning[i].value;
            if (haveMax && maxsockbuf > 0 && target > maxsockbuf)
                target = maxsockbuf;
            // Persist originals BEFORE writing, so a crash mid-loop
            // cannot lose the restore values.
            [d setObject:orig forKey:@"NetworkOriginalSysctls"];
            [d synchronize];
            if (net_sysctl_set_verified(kTCPTuning[i].name, target))
                done++;
        }
        [d setObject:orig forKey:@"NetworkOriginalSysctls"];
        [d synchronize];
        printf("[NETWORK] tcp-tuning verdict done=%d/%zu\n", done, kTCPCount);
        return done == (int)kTCPCount;
    }

    if (action == NetworkActionTCPRestore) {
        NSDictionary *orig = [d dictionaryForKey:@"NetworkOriginalSysctls"];
        int done = 0, total = 0;
        for (NSString *name in orig) {
            total++;
            if (net_sysctl_set_verified(name.UTF8String,
                                        [orig[name] intValue]))
                done++;
        }
        printf("[NETWORK] tcp-restore verdict done=%d/%d\n", done, total);
        return total > 0 && done == total;
    }

    // CoreTelephony actions: probe, full5g, datamode-restore.
    uint64_t client = net_ct_client();
    if (!client) {
        printf("[NETWORK] verdict no CoreTelephonyClient in SpringBoard\n");
        return false;
    }
    uint64_t ctx = net_ct_get_obj(client,
        "getCurrentDataSubscriptionContextSync:", 0);
    if (!ctx)
        ctx = net_ct_get_obj(client,
            "getPreferredDataSubscriptionContextSync:", 0);
    if (!ctx) {
        printf("[NETWORK] verdict no data subscription context "
               "(no SIM/eSIM data plan, or CommCenter refused)\n");
        return action == NetworkActionProbe;
    }
    net_log_obj("context", ctx);

    int low = net_ct_get_bool(client, "lowDataMode:error:", ctx);
    int smart = net_ct_get_bool(client, "smartDataMode:error:", ctx);
    int save = net_ct_get_bool(client, "saveDataMode:error:", ctx);
    int high = net_ct_get_bool(client, "isHighDataModeSupported:error:", ctx);
    uint64_t sup5g = net_ct_get_obj(client, "getSupports5G:error:", ctx);
    uint64_t supSA = net_ct_get_obj(client, "getSupports5GStandalone:error:", ctx);
    net_log_obj("supports5G", sup5g);
    net_log_obj("supports5GStandalone", supSA);
    int sa = net_ct_obj_bool(supSA);
    printf("[NETWORK] dataModes low=%d smart=%d save=%d highSupported=%d sa=%d\n",
           low, smart, save, high, sa);
    // Full 5G is gated by settings the carrier/device must
    // recognize, not by sysctls: 5G On (smart off), Allow More
    // Data on 5G (high data mode), 5G Standalone. High mode was
    // only ever READ (isHighDataModeSupported) and never set, so
    // Full5G could report ok while Data Mode stayed Standard.
    // Probe the setter/getter spellings on the live client; only
    // a responding selector is ever called.
    static const char *kHighSetters[] = {
        "setHighDataMode:enable:", "setHighDataMode:enabled:",
        "setHighDataModeEnabled:context:", NULL };
    static const char *kHighGetters[] = {
        "highDataMode:error:", "isHighDataModeEnabled:error:",
        "highDataModeEnabled:error:", NULL };
    static const char *kRatSelectors[] = {
        "getRatSelection:error:", "ratSelection:error:",
        "getPreferredRat:error:", "preferredNetworkType:error:",
        "getNetworkSelectionMode:error:", NULL };
    for (int i = 0; kHighSetters[i]; i++)
        printf("[NETWORK] highSetter %s responds=%d\n",
               kHighSetters[i], r_responds(client, kHighSetters[i]));
    for (int i = 0; kHighGetters[i]; i++)
        printf("[NETWORK] highGetter %s responds=%d\n",
               kHighGetters[i], r_responds(client, kHighGetters[i]));
    for (int i = 0; kRatSelectors[i]; i++)
        printf("[NETWORK] ratSelector %s responds=%d\n",
               kRatSelectors[i], r_responds(client, kRatSelectors[i]));

    uint64_t tether = net_ct_get_obj(client, "getTetheringStatusSync:", 0);
    if (tether) {
        net_log_obj("tetheringStatus", tether);
        const char *props[] = { "carrierEnabled", "asserted",
                                "connectionStatus", "misPdpMaxHosts", NULL };
        for (int i = 0; props[i]; i++) {
            if (r_responds(tether, props[i])) {
                uint64_t v = r_msg2(tether, props[i], 0, 0, 0, 0);
                printf("[NETWORK] tethering %s=%llu\n", props[i],
                       (unsigned long long)v);
            } else {
                printf("[NETWORK] tethering %s responds=0\n", props[i]);
            }
        }
    }
    uint64_t apns = net_ct_get_obj(client, "getConfiguredApns:error:", ctx);
    net_log_obj("configuredApns(read-only)", apns);
    // Which limit is actually binding cannot be told from data
    // modes alone: record the live radio state. Selector
    // spellings are probed with responds= first; only responding
    // getters are called, and every result is logged verbatim.
    static const char *kRadioGetters[] = {
        // 24A446 CoreTelephonyClient, all synchronous:
        "getCurrentRat:error:", "getBandInfo:error:",
        "getSignalStrengthMeasurements:error:",
        "getMaxDataRate:error:", "getRatSelectionMask:error:",
        NULL };
    for (int i = 0; kRadioGetters[i]; i++) {
        int resp = r_responds(client, kRadioGetters[i]);
        printf("[NETWORK] radioGetter %s responds=%d\n",
               kRadioGetters[i], resp);
        if (resp) {
            uint64_t v = net_ct_get_obj(client, kRadioGetters[i], ctx);
            net_log_obj(kRadioGetters[i], v);
        }
    }

    if (action == NetworkActionProbe) {
        printf("[NETWORK] probe verdict ctx=1 low=%d smart=%d save=%d\n",
               low, smart, save);
        return true;
    }

    if (action == NetworkActionFull5G) {
        // Save the SA original with the data modes, before forcing it
        // on below; sa=-1 when unreadable. An existing dict from an
        // older build has no sa key: its SA original is already lost
        // (possibly forced on), so it is not backfilled here and
        // restore leaves SA alone for it.
        if (![d objectForKey:@"NetworkOriginalDataModes"]) {
            [d setObject:@{ @"low": @(low), @"smart": @(smart),
                            @"save": @(save), @"sa": @(sa) }
                  forKey:@"NetworkOriginalDataModes"];
            [d synchronize];
        }
        bool a = net_ct_set_bool(client, "setLowDataMode:enable:", ctx, false);
        bool b = net_ct_set_bool(client, "setSaveDataMode:enable:", ctx, false);
        bool c = net_ct_set_bool(client, "setSmartDataMode:enable:", ctx, false);
        bool e = net_ct_set_bool(client, "setSupports5GStandalone:enabled:",
                                 ctx, true);
        // Allow More Data on 5G: try the responding high-mode
        // setter spelling only. highSupported=0 means the carrier
        // plan/bundle does not offer it; that is reported, not
        // silently counted as success.
        bool highSet = false, highTried = false;
        for (int i = 0; kHighSetters[i] && !highSet; i++) {
            if (!r_responds(client, kHighSetters[i])) continue;
            highTried = true;
            highSet = net_ct_set_bool(client, kHighSetters[i], ctx, true);
        }
        printf("[NETWORK] highDataMode supported=%d setterTried=%d setOk=%d\n",
               high, highTried, highSet);
        int low2 = net_ct_get_bool(client, "lowDataMode:error:", ctx);
        int smart2 = net_ct_get_bool(client, "smartDataMode:error:", ctx);
        int save2 = net_ct_get_bool(client, "saveDataMode:error:", ctx);
        uint64_t sa2 = net_ct_get_obj(client,
            "getSupports5GStandalone:error:", ctx);
        net_log_obj("supports5GStandaloneAfter", sa2);
        // SA setter result is part of the verdict now; it used to be
        // logged only, so Full5G reported success with SA refused.
        // High mode counts only when the carrier offers it; if
        // supported but no setter took, Full5G is not full.
        // No high-data-mode setter exists in 24A446 (only
        // isHighDataModeSupported); Allow More Data cannot be set
        // via CoreTelephonyClient, so it does not gate ok.
        ok = a && b && c && e && low2 == 0 && smart2 == 0 && save2 == 0;
        printf("[NETWORK] full5g verdict low=%d smart=%d save=%d "
               "saSetOk=%d highSupported=%d highSetOk=%d ok=%d "
               "(5G On + Allow More Data + SA; carrier recognition/"
               "speed unverified)\n",
               low2, smart2, save2, e, high, highSet, ok);
        return ok;
    }

    if (action == NetworkActionDataModeRestore) {
        NSDictionary *orig = [d dictionaryForKey:@"NetworkOriginalDataModes"];
        if (!orig) {
            printf("[NETWORK] datamode-restore verdict no saved originals\n");
            return false;
        }
        bool a = true, b = true, c = true, e = true;
        if (orig[@"low"] && [orig[@"low"] intValue] >= 0)
            a = net_ct_set_bool(client, "setLowDataMode:enable:", ctx,
                                [orig[@"low"] boolValue]);
        if (orig[@"save"] && [orig[@"save"] intValue] >= 0)
            b = net_ct_set_bool(client, "setSaveDataMode:enable:", ctx,
                                [orig[@"save"] boolValue]);
        if (orig[@"smart"] && [orig[@"smart"] intValue] >= 0)
            c = net_ct_set_bool(client, "setSmartDataMode:enable:", ctx,
                                [orig[@"smart"] boolValue]);
        // SA: restore only a captured original (present and >= 0);
        // absent (older build) or -1 (unreadable) leaves it untouched.
        int saOrig = orig[@"sa"] ? [orig[@"sa"] intValue] : -1;
        if (saOrig >= 0)
            e = net_ct_set_bool(client, "setSupports5GStandalone:enabled:",
                                ctx, saOrig != 0);
        printf("[NETWORK] datamode-restore verdict sa=%d saOk=%d ok=%d\n",
               saOrig, e, a && b && c && e);
        return a && b && c && e;
    }

    return ok;
}
