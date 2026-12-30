//
//  xpc_probe.m
//  Cyanide
//
//  See xpc_probe.h.
//

#import "xpc_probe.h"
#import "remote_objc.h"
#import "../LogTextView.h"

#import <stdio.h>
#import <string.h>
#import <unistd.h>

typedef struct {
    const char *group;    // daemon / process group (audit §2)
    const char *service;  // real MachService name, 24A446 plist
    const char *note;     // what a live connection would unlock
} xp_target;

// Controls first and last. Everything between is one representative
// service per conditional group from the reachability audit; a
// group with several services gets its least-privileged-looking
// read-side service, not the write side.
static const xp_target kTargets[] = {
    { "control-absent", "com.apple.internal.prototyped",
      "known absent; pid must stay 0" },
    { "chronod", "com.apple.chrono.controlcenter",
      "Control Center controls data side" },
    { "chronod", "com.apple.chrono.widgetcenterconnection",
      "widget descriptors/timelines" },
    { "usernotificationsd", "com.apple.usernotifications.settings-vendor",
      "notification settings/permissions read" },
    { "usernotificationsd",
      "com.apple.bulletinboard.settingspersistenceconnection",
      "bulletin settings persistence" },
    { "runningboardd", "com.apple.runningboard",
      "assertions / jetsam priority" },
    { "assertion_agent", "com.apple.mobile.assertion_agent",
      "process assertions" },
    { "backboardd", "com.apple.backlightd",
      "backlight service" },
    { "backboardd", "com.apple.AttentionAwareness",
      "attention awareness service" },
    { "backboardd", "com.apple.backboard.display.services",
      "display services" },
    { "locationd", "com.apple.locationd.simulation",
      "location simulation spread (LocationSim question)" },
    { "locationd", "com.apple.locationd.synchronous",
      "synchronous location client" },
    { "sysdiagnose", "com.apple.sysdiagnose.service.xpc",
      "sysdiagnose capture" },
    { "diagnosticservicesd", "com.apple.diagnosticservicesd",
      "diagnostics sessions" },
    { "enhancedloggingd", "com.apple.enhancedloggingd.xpc",
      "enhanced logging bug sessions" },
    { "PerfPowerServices", "com.apple.powerlogd.XPCService.xpc",
      "powerlog internal values (Powercuff question)" },
    { "perfpowermetricd", "com.apple.PerfPowerMetricMonitor.xpc",
      "perf/power metrics" },
    { "appmanagedfeaturesd", "com.apple.appmanagedfeatures.testing",
      "restrictions testing service" },
    { "appmanagedfeaturesd", "com.apple.appmanagedfeatures.restrictions",
      "restrictions service" },
    { "devicerecoveryd", "com.apple.DeviceRecoveryService",
      "device recovery (Recovery Assistant successor)" },
    { "carrierutilitiesd", "com.apple.fieldTestMenud.xpc",
      "Field Test back end" },
    { "tccd", "com.apple.tccd",
      "TCC permission state read" },
    { "sharingd", "com.apple.sharingd",
      "AirDrop/sharing service" },
    { "mediaremoted", "com.apple.mediaremoted.xpc",
      "now playing / media remote" },
    { "callservicesd", "com.apple.callkit.service",
      "call state service" },
    { "assistantd", "com.apple.assistant.settings",
      "assistant settings" },
    { "searchd", "com.apple.searchd",
      "Spotlight index service" },
    { "installd", "com.apple.mobile.installd",
      "install service" },
    { "lsd", "com.apple.lsd.diagnostics",
      "LaunchServices diagnostics" },
    { "hangtracerd", "com.apple.hangtracerd",
      "hang reports" },
    { "spindump", "com.apple.spindump",
      "spindump capture" },
    { "tailspind", "com.apple.tailspind",
      "tailspin capture" },
    { "wifid", "com.apple.private.corewifi.readonly-xpc",
      "Wi-Fi read-only service" },
    { "bluetoothd", "com.apple.server.bluetooth",
      "Bluetooth service" },
    { "control-present", "com.apple.ScreenTimeAgent.private",
      "SB entitlement proven; pid must become non-zero" },
};

// One connection, judged by processIdentifier. Returns the pid
// (0 = never connected within the bounded wait, -1 = could not
// even build the connection object).
static const xp_target kDeveloperModeTargets[] = {
    { "axAuditDaemon",
      "com.apple.accessibility.axAuditDaemon.deviceservice.xpc",
      "accessibility audit daemon" },
    { "gputoolsserviced", "com.apple.gputools.service",
      "GPU tools service" },
    { "instruments", "com.apple.instruments.deviceservice.xpc",
      "Instruments DTServiceHub" },
    { "sysmond", "com.apple.sysmond",
      "system monitor daemon" },
    { "swiftuitraced", "com.apple.swiftuitracingsupport.xpc",
      "SwiftUI tracing daemon" },
};

static int xp_probe_service(uint64_t connCls, const xp_target *target)
{
    uint64_t name = r_nsstr_retained(target->service);
    if (!r_is_objc_ptr(name)) return -1;
    uint64_t alloc = r_msg2_main(connCls, "alloc", 0, 0, 0, 0);
    uint64_t connection = r_is_objc_ptr(alloc)
        ? r_msg2_main(alloc, "initWithMachServiceName:options:",
                      name, 0, 0, 0)
        : 0;
    r_release(name);
    if (!r_is_objc_ptr(connection)) return -1;
    if (r_responds(connection, "resume"))
        r_msg2_main(connection, "resume", 0, 0, 0, 0);
    // On-demand daemons need a moment to launch; bounded wait,
    // early exit once the pid appears. Absent services pay the
    // full wait once -- that is the verdict, not a hang.
    int pid = 0;
    for (int i = 0; i < 8; i++) {
        if (r_responds(connection, "processIdentifier"))
            pid = (int)(int64_t)r_msg2_main(connection,
                                            "processIdentifier",
                                            0, 0, 0, 0);
        if (pid > 0) break;
        usleep(50000);
    }
    if (r_responds(connection, "invalidate"))
        r_msg2_main(connection, "invalidate", 0, 0, 0, 0);
    r_release(connection);
    return pid;
}

static bool xp_run_table(const xp_target *table, unsigned count,
                         bool withControls)
{
    uint64_t connCls = r_class("NSXPCConnection");
    printf("[XPCPROBE] diag: NSXPCConnection=0x%llx targets=%u\n",
           (unsigned long long)connCls, count);
    if (!r_is_objc_ptr(connCls) ||
        !r_responds(connCls, "alloc")) {
        log_user("[XPCPROBE] NSXPCConnection unavailable in "
                 "SpringBoard; probe stopped. Nothing was changed.\n");
        return false;
    }
    int connected = 0, absent = 0, failed = 0;
    int controlAbsentPid = -1, controlPresentPid = -1;
    for (unsigned i = 0; i < count; i++) {
        const xp_target *target = &table[i];
        int pid = xp_probe_service(connCls, target);
        printf("[XPCPROBE] %s %s pid=%d (%s)\n",
               target->group, target->service, pid, target->note);
        if (strcmp(target->group, "control-absent") == 0)
            controlAbsentPid = pid;
        else if (strcmp(target->group, "control-present") == 0)
            controlPresentPid = pid;
        else if (pid > 0)
            connected++;
        else if (pid == 0)
            absent++;
        else
            failed++;
    }
    int targets = (int)count - (withControls ? 2 : 0);
    printf("[XPCPROBE] diag: verdict connected=%d/%d absent=%d "
           "failed=%d controlAbsentPid=%d controlPresentPid=%d\n",
           connected, targets, absent, failed,
           controlAbsentPid, controlPresentPid);
    log_user("[XPCPROBE] Done: %d/%d daemon services accepted a "
             "connection from SpringBoard, %d never connected, "
             "%d could not be probed. Controls: absent=%d "
             "(must be 0), present=%d (must be >0). A connection "
             "is transport only; services that check entitlement "
             "on the first message are still undecided. Nothing "
             "was changed.\n",
             connected, targets, absent, failed,
             controlAbsentPid, controlPresentPid);
    // The probe itself worked if both controls behaved; individual
    // absent services are results, not failures. Without controls
    // (Developer Mode table) the probe worked if it could run at
    // all; absent daemons are the expected result when Developer
    // Mode is off.
    if (!withControls) return failed == 0;
    return controlAbsentPid == 0 && controlPresentPid > 0;
}

bool xpc_probe_in_session(void)
{
    return xp_run_table(kTargets,
                        sizeof(kTargets) / sizeof(kTargets[0]), true);
}

bool xpc_probe_developer_mode_in_session(void)
{
    printf("[XPCPROBE] diag: Developer Mode daemon table "
           "(5 jobs, LimitLoadToDeveloperMode)\n");
    return xp_run_table(kDeveloperModeTargets,
                        sizeof(kDeveloperModeTargets) /
                            sizeof(kDeveloperModeTargets[0]),
                        false);
}
