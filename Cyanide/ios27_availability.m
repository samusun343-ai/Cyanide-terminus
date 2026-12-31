//
//  ios27_availability.m
//  Cyanide
//

#import "ios27_availability.h"
#import "SettingsViewController.h"
#import "LaraViewController.h"
#import "kexploit/offsets.h"

static NSString * const kLive    = @"Live tweaks aren't available on iOS 27 yet.";
static NSString * const kFiles   = @"Needs file access, which isn't available on iOS 27 yet.";
static NSString * const kProcess = @"Needs access to another system process, which isn't available on iOS 27 yet.";
static NSString * const kAdapt   = @"Not adapted to iOS 27 yet.";

static BOOL ios27_applies(void)
{
    static BOOL applies;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        applies = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27;
    });
    return applies;
}

NSString *ios27_unavailable_key(NSString *enabledKey)
{
    if (!enabledKey || !ios27_applies()) return nil;
    static NSDictionary<NSString *, NSString *> *blocked;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        blocked = @{
            // Everything that keeps the SpringBoard session open or runs a
            // loop (see settings_each_springboard_cleanup_entry).
            kSettingsStatBarEnabled:         kLive,
            kSettingsNSBarEnabled:           kLive,
            kSettingsNiceBarLiteEnabled:     kLive,
            kSettingsAxonLiteEnabled:        kLive,
            // Themer/SnowBoardLite are SpringBoard-autonomous on 27
            // (graft+seed+SB repair timer/observer, cleanup entry NO/NO);
            // not blocked. App-side live loop stays off on 27.
            // LiveWP is SpringBoard-autonomous (state + dim/undim observers,
            // cleanup entry NO/NO); not blocked.
            kSettingsStageStripEnabled:      kLive,
            // FastLockX Lite is SpringBoard-autonomous (timers + observers,
            // cleanup entry NO/NO) and adapted to 27.0.1; not blocked.
            kSettingsQuickLoaderEnabled:     kLive,
            kSettingsRepoTweaksEnabled:      kLive,
            kSettingsPowercuffEnabled:          kProcess,   // thermalmonitord
            kSettingsCarPlayWithoutSiriEnabled: kProcess,   // CarPlay
            kSettingsSBToolsWithTweaks:      kAdapt,
        };
    });
    return blocked[enabledKey];
}

NSString *ios27_unavailable_section(NSInteger settingsSection)
{
    if (!ios27_applies()) return nil;
    switch ((SettingsSection)settingsSection) {
        case SectionStatBar:         return ios27_unavailable_key(kSettingsStatBarEnabled);
        case SectionNSBar:           return ios27_unavailable_key(kSettingsNSBarEnabled);
        case SectionNiceBarLite:     return ios27_unavailable_key(kSettingsNiceBarLiteEnabled);
        case SectionAxonLite:        return ios27_unavailable_key(kSettingsAxonLiteEnabled);
        case SectionStageStrip:      return ios27_unavailable_key(kSettingsStageStripEnabled);
        case SectionGravityLite:     return ios27_unavailable_key(kSettingsGravityLiteEnabled);
        case SectionThemer:          return ios27_unavailable_key(kSettingsThemerEnabled);
        case SectionSnowBoardLite:   return ios27_unavailable_key(kSettingsSnowBoardLiteEnabled);
        case SectionLiveWP:          return ios27_unavailable_key(kSettingsLiveWPEnabled);
        case SectionFastLockXLite:   return ios27_unavailable_key(kSettingsFastLockXLiteEnabled);
        case SectionQuickLoader:     return ios27_unavailable_key(kSettingsQuickLoaderEnabled);
        case SectionRepoTweaks:      return ios27_unavailable_key(kSettingsRepoTweaksEnabled);
        case SectionPowercuff:       return ios27_unavailable_key(kSettingsPowercuffEnabled);
        case SectionCarPlay:         return ios27_unavailable_key(kSettingsCarPlayWithoutSiriEnabled);
        case SectionFloatingDock:    return ios27_unavailable_key(kSettingsFloatingDockEnabled);
        // Its Location Services switch works through SpringBoard and stays on
        // in the Control Center button and the Shortcuts action.
        case SectionLocationSim:     return kProcess;
        // OTA, Supervision, and Watch Pairing write data-volume plists through
        // Terminus sandbox tokens (terminus_sbx.m) and APFS chmod/chown.
        case SectionCallRecordingSound: return ios27_unavailable_tool(@"callrecording");
        case SectionHideHomeBar:     return ios27_unavailable_tool(@"homebar");
        default:                     return nil;
    }
}

NSString *ios27_unavailable_tool(NSString *tool)
{
    if (!tool || !ios27_applies()) return nil;
    static NSDictionary<NSString *, NSString *> *blocked;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *(^lara)(LaraTool) = ^NSString *(LaraTool t) {
            return [NSString stringWithFormat:@"lara.%ld", (long)t];
        };
        blocked = @{
            // The Process Viewer reads no kernel memory; Force Quit's does.
            @"kernelprocmgr": kProcess,
            // Still needs rootfs page-cache writes. Call Recording Sound,
            // MobileGestalt, Daemon Manager, System Cleanup and 3-App Limit
            // use Terminus root tokens / APFS inode writes.
            @"homebar":       kFiles,
            // These attach to other processes or rewrite system font pages.
            lara(LaraToolJIT):         kProcess,
            lara(LaraToolDecrypt):     kProcess,
            lara(LaraToolFonts):       kFiles,
            // SpringBoard Tools: Lara screen only on iOS 27 (manual
            // Apply, one-shot, no session pin). Apply-with-Tweaks
            // auto-apply (kSettingsSBToolsWithTweaks) stays kAdapt
            // until every item is measured on 27.0.1.
        };
    });
    return blocked[tool];
}
