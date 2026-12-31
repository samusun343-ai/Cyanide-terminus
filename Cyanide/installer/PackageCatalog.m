//
//  PackageCatalog.m
//  Cyanide
//

#import "PackageCatalog.h"
#import "../SettingsViewController.h"
#import "../ios27_availability.h"
#import "../tweaks/RepoTweaks.h"
#import "../tweaks/experimental_tweaks.h"

@interface Package ()
@property (nonatomic, readwrite, copy) NSString *symbolName;
@property (nonatomic, readwrite, copy) NSString *author;
@end

@implementation PackageCatalog

static NSString *catalog_string_or_empty(id value)
{
    return [value isKindOfClass:NSString.class] ? (NSString *)value : @"";
}

static NSArray<NSString *> *catalog_repotweaks_urls(NSUserDefaults *d)
{
    id raw = [d objectForKey:@"RepoTweaksURLs"];
    if (![raw isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSString *> *urls = [NSMutableArray array];
    for (id value in (NSArray *)raw) {
        if ([value isKindOfClass:NSString.class]) [urls addObject:value];
    }
    return urls;
}

static NSDictionary *catalog_repotweaks_caches(NSUserDefaults *d)
{
    id raw = [d objectForKey:@"RepoTweaksCaches"];
    return [raw isKindOfClass:NSDictionary.class] ? (NSDictionary *)raw : @{};
}

static BOOL catalog_repo_script_requires_native_bridge(NSString *rawScript)
{
    if (![rawScript isKindOfClass:NSString.class] || rawScript.length == 0) return NO;
    return [rawScript containsString:@"nativeCallBuff"] ||
           [rawScript containsString:@"runOnMainEvaluate"] ||
           [rawScript containsString:@"Native.callSymbol"];
}

// Why a package can't run on this iOS, or nil.
static NSString *catalog_ios27_reason(Package *pkg)
{
    return ios27_unavailable_key(pkg.enabledKey) ?: ios27_unavailable_section(pkg.settingsSection);
}

// Packaged but blocked on iOS 27: say so in the descriptions themselves, not
// only in the install-disabled banner, so the Installer list/detail never
// presents a dead switch as live. The reason comes from the same
// ios27_availability table that disables the install, so the label appears
// and disappears with the block. Descriptions are readonly after
// construction, hence labelling at construction time.
static NSString *catalog_blocked_short(NSString *description, NSString *reason)
{
    if (!reason) return description;
    return description.length
        ? [NSString stringWithFormat:@"Unavailable on iOS 27 \u2014 %@", description]
        : @"Unavailable on iOS 27";
}

static NSString *catalog_blocked_long(NSString *description, NSString *reason)
{
    if (!reason) return description;
    return description.length
        ? [NSString stringWithFormat:@"Unavailable on iOS 27. %@\n\n%@", reason, description]
        : [NSString stringWithFormat:@"Unavailable on iOS 27. %@", reason];
}

// Powercuff is stronger than blocked: its only apply path looks up
// CPMSHelper in thermalmonitord (powercuff.m), and that class was not found
// in the iOS 27.0.1 (24A446) shared cache, so applying fails on that build.
// Deprecate-label it on iOS 27 instead of hiding it: it stays listed (in a
// Deprecated section, install disabled) so an existing install can still be
// removed and the reason stays visible. No selector guessing; a real fix
// needs thermalmonitord API research first.
static NSString * const kPowercuffDeprecatedReason =
    @"Deprecated on iOS 27: Powercuff's CPMSHelper target class was not "
    @"found in the iOS 27.0.1 (24A446) shared cache, so it cannot apply "
    @"there and stays disabled on iOS 27. It is listed only so an existing "
    @"install can be removed; there is no replacement yet.";

static NSString *catalog_deprecated_short(NSString *description)
{
    return description.length
        ? [NSString stringWithFormat:@"Deprecated on iOS 27 \u2014 %@", description]
        : @"Deprecated on iOS 27 \u2014 no CPMSHelper target class in 24A446";
}

+ (NSArray<Package *> *)repoPackages
{
    if (!repotweaks_sources_enabled()) return @[];
    repotweaks_seed_default_repos();

    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSDictionary *caches = catalog_repotweaks_caches(d);
    NSMutableArray<Package *> *packages = [NSMutableArray array];

    for (NSString *url in catalog_repotweaks_urls(d)) {
        id repoRaw = caches[url];
        if (![repoRaw isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *repo = (NSDictionary *)repoRaw;
        NSString *repoName = catalog_string_or_empty(repo[@"repoName"]);
        NSString *author = catalog_string_or_empty(repo[@"author"]);
        id tweaksRaw = repo[@"tweaks"];
        if (![tweaksRaw isKindOfClass:NSArray.class]) continue;

        for (id tweakRaw in (NSArray *)tweaksRaw) {
            if (![tweakRaw isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *tweak = (NSDictionary *)tweakRaw;
            NSString *tweakID = catalog_string_or_empty(tweak[@"id"]);
            NSString *name = catalog_string_or_empty(tweak[@"name"]);
            NSString *scriptURL = catalog_string_or_empty(tweak[@"scriptURL"]);
            if (tweakID.length == 0 || name.length == 0 || scriptURL.length == 0) continue;

            NSString *identifier = [NSString stringWithFormat:@"repo.%@", repotweaks_storage_key(url, tweakID)];
            NSString *nativeKey = repotweaks_native_enabled_key(url, tweakID);
            NSString *ios27Reason = ios27_unavailable_key(nativeKey ?: kSettingsQuickLoaderEnabled);
            BOOL deprecatedPowercuff = ios27Reason &&
                [nativeKey isEqualToString:kSettingsPowercuffEnabled];
            NSString *repoShort = catalog_string_or_empty(tweak[@"description"]);
            if (deprecatedPowercuff) {
                repoShort = catalog_deprecated_short(repoShort);
            } else if (ios27Reason) {
                repoShort = catalog_blocked_short(repoShort, ios27Reason);
            }
            Package *pkg = [[Package alloc] initRepoTweakWithIdentifier:identifier
                                                                   name:name
                                                       shortDescription:repoShort
                                                                version:catalog_string_or_empty(tweak[@"version"])
                                                                 author:author
                                                               repoName:repoName
                                                                repoURL:url
                                                            repoTweakID:tweakID
                                                           repoScriptURL:scriptURL];
            NSString *symbol = catalog_string_or_empty(tweak[@"symbol"]);
            if (symbol.length > 0) pkg.symbolName = symbol;
            NSString *tweakAuthor = catalog_string_or_empty(tweak[@"author"]);
            if (tweakAuthor.length > 0) pkg.author = tweakAuthor;
            NSString *rawScript = [d stringForKey:repotweaks_script_defaults_key(url, tweakID)];
            NSString *unsupportedReason = repotweaks_unsupported_reason(tweak) ?:
                (deprecatedPowercuff ? kPowercuffDeprecatedReason : ios27Reason);
            if (unsupportedReason.length > 0) {
                pkg.installDisabledReason = unsupportedReason;
                pkg.unstableWarning = unsupportedReason;
            } else if (rawScript.length == 0) {
                pkg.installDisabledReason = @"Refresh this source from the Sources tab before installing.";
            } else if (pkg.repoTweakUsesQuickLoader && catalog_repo_script_requires_native_bridge(rawScript)) {
                pkg.installDisabledReason = @"This repo tweak needs a dedicated Cyanide native backend before it can install.";
            }
            [packages addObject:pkg];
        }
    }

    return [packages sortedArrayUsingComparator:^NSComparisonResult(Package *a, Package *b) {
        return [a.name caseInsensitiveCompare:b.name];
    }];
}

// Underlying section indices for the detail-mode SettingsViewController push.
// Defined directly from the shared SettingsSection enum (SettingsViewController.h)
// so they track the enum automatically — the previous hand-copied numbers had
// drifted (e.g. kSecLayoutExtras was 15 = SectionSnowBoardLite, so "Customize
// Home Layout Extras" opened the theme selector).
static const NSInteger kSecSBC              = SectionSBC;
static const NSInteger kSecStatBar          = SectionStatBar;
static const NSInteger kSecNSBar            = SectionNSBar;
static const NSInteger kSecNiceBarLite      = SectionNiceBarLite;
static const NSInteger kSecAxonLite         = SectionAxonLite;
static const NSInteger kSecStageStrip       = SectionStageStrip;
static const NSInteger kSecPowercuff        = SectionPowercuff;
static const NSInteger kSecDragCoefficient  = SectionDragCoefficient;
static const NSInteger kSecLayoutExtras     = SectionLayoutExtras;
static const NSInteger kSecThemer           = SectionThemer;
static const NSInteger kSecSnowBoardLite    = SectionSnowBoardLite;
static const NSInteger kSecLiveWP           = SectionLiveWP;
static const NSInteger kSecLocationSim      = SectionLocationSim;
static const NSInteger kSecAppSwitcherGrid  = SectionAppSwitcherGrid;
static const NSInteger kSecFloatingDock     = SectionFloatingDock;
static const NSInteger kSecFastLockXLite    = SectionFastLockXLite;
static const NSInteger kSecQuickLoader      = SectionQuickLoader;
static const NSInteger kSecRepoTweaks       = SectionRepoTweaks;
static const NSInteger kSecCarPlay          = SectionCarPlay;
static const NSInteger kSecSwitcherAutoClose = SectionSwitcherAutoClose;
static const NSInteger kSecLockGlyph        = SectionLockGlyph;
static const NSInteger kSecSBInternal       = SectionSBInternalSettings;
static const NSInteger kSecMascot           = SectionMascot;
static const NSInteger kSecShyLabels        = SectionShyLabels;
static const NSInteger kSecCozyBadges       = SectionCozyBadges;
static const NSInteger kSecStageManager     = SectionStageManager;
static const NSInteger kSecNetwork          = SectionNetwork;
static const NSInteger kSecScreenTime       = SectionScreenTime;
static const NSInteger kSecControlCenter    = SectionControlCenter;
static const NSInteger kSecGravityLite      = SectionGravityLite;

+ (NSArray<Package *> *)allPackages
{
    NSArray<Package *> *full = [self allPackagesIncludingExperimental];
    BOOL experimentalOn = [[NSUserDefaults standardUserDefaults]
                            boolForKey:kSettingsExperimentalTweaksEnabled];

    NSMutableArray<Package *> *out = [NSMutableArray arrayWithCapacity:full.count];
    for (Package *p in full) {
        if (p.creatorOnly) continue;
        if (p.experimental && !experimentalOn) continue;
        [out addObject:p];
    }
    return out;
}

+ (NSArray<Package *> *)allPackagesIncludingExperimental
{
    static NSArray<Package *> *list;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *version = @"1.0";
        Package *statBar = [[Package alloc] initWithIdentifier:@"com.darksword.statbar"
                                           name:@"StatBar"
                               shortDescription:catalog_blocked_short(@"Battery temperature + free RAM overlay", ios27_unavailable_key(kSettingsStatBarEnabled))
                                longDescription:catalog_blocked_long(@"Installs an overlay window in SpringBoard that shows live battery temperature and free RAM next to the system status bar. Refresh timing is adjustable so you can trade live updates for battery life.\n\nConfigure units, visible metrics, and refresh speed in the Settings tab.", ios27_unavailable_key(kSettingsStatBarEnabled))
                                        version:version
                                         author:@"zeroxjf"
                                       category:@"Status Bar"
                                     symbolName:@"thermometer.medium"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsStatBarEnabled
                                          isNew:NO];
        statBar.settingsSection = kSecStatBar;

        Package *nsBar = [[Package alloc] initWithIdentifier:@"com.darksword.nsbar"
                                           name:@"NSBar"
                               shortDescription:catalog_blocked_short(@"Network speed overlay in the status bar", ios27_unavailable_key(kSettingsNSBarEnabled))
                                longDescription:catalog_blocked_long(@"Displays real-time download and upload speed in a compact SpringBoard status-bar overlay. Pick its corner or center position in Settings.\n\nPorted from d1y/cyanide-ios.", ios27_unavailable_key(kSettingsNSBarEnabled))
                                        version:version
                                         author:@"d1y"
                                       category:@"Status Bar"
                                     symbolName:@"network"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsNSBarEnabled
                                          isNew:NO];
        nsBar.settingsSection = kSecNSBar;

        Package *niceBarLite = [[Package alloc] initWithIdentifier:@"com.darksword.nicebarlite"
                                           name:@"NiceBar Lite"
                               shortDescription:catalog_blocked_short(@"NiceBar-style status labels", ios27_unavailable_key(kSettingsNiceBarLiteEnabled))
                                longDescription:catalog_blocked_long(@"Adds configurable text labels around the status bar. Slots can show custom text, date/time formats, and system values such as battery, memory, network speed, uptime, IP address, disk space, thermal state, and traffic counters.\n\nPorted from d1y/cyanide-ios.", ios27_unavailable_key(kSettingsNiceBarLiteEnabled))
                                        version:version
                                         author:@"d1y"
                                       category:@"Status Bar"
                                     symbolName:@"textformat.size"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsNiceBarLiteEnabled
                                          isNew:NO];
        niceBarLite.settingsSection = kSecNiceBarLite;

#if CYANIDE_EXPERIMENTAL_TWEAKS_AVAILABLE
#endif

        Package *sbc = [[Package alloc] initWithIdentifier:@"com.darksword.sbcustomizer"
                                           name:@"SBCustomizer"
                               shortDescription:@"Custom dock, grid, app placement, and page counts"
                                longDescription:@"Customizes the dock icon count and the home screen icon grid (columns and rows). It can move a selected app into a newly available Dock slot, optionally hide icon labels, and apply separate icon capacities to the first and remaining Home Screen pages.\n\nThe Watusi WhatsApp duplicate is selected by default for the optional Dock move; enter another app's bundle identifier in Settings to change it."
                                        version:@"1.1"
                                         author:@"zeroxjf / Kolbicz"
                                       category:@"Home Screen"
                                     symbolName:@"square.grid.3x3.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsSBCEnabled
                                          isNew:NO];
        sbc.settingsSection = kSecSBC;

        Package *powercuff = [[Package alloc] initWithIdentifier:@"com.darksword.powercuff"
                                           name:@"Powercuff"
                               shortDescription:ios27_unavailable_key(kSettingsPowercuffEnabled)
                                   ? catalog_deprecated_short(nil)
                                   : @"Underclock the CPU/GPU thermal pressure"
                                longDescription:ios27_unavailable_key(kSettingsPowercuffEnabled)
                                   ? [NSString stringWithFormat:@"%@\n\nOn iOS versions where it still works:\n%@",
                                        kPowercuffDeprecatedReason, @"Drives thermalmonitord with synthetic thermal pressure to underclock the CPU and GPU. Useful for cooling-sensitive workloads or extending runtime under load. Effects persist until reboot.\n\nNominal is the daily-use default. Light, Moderate, and Heavy intentionally underclock the CPU more, so lag and slower app launches mean it is working as intended. Those levels can be too slow for comfortable day-to-day use, especially on older devices.\n\nPick a level in the Settings tab."]
                                   : @"Drives thermalmonitord with synthetic thermal pressure to underclock the CPU and GPU. Useful for cooling-sensitive workloads or extending runtime under load. Effects persist until reboot.\n\nNominal is the daily-use default. Light, Moderate, and Heavy intentionally underclock the CPU more, so lag and slower app launches mean it is working as intended. Those levels can be too slow for comfortable day-to-day use, especially on older devices.\n\nPick a level in the Settings tab."
                                        version:version
                                         author:@"rpetrich"
                                       category:ios27_unavailable_key(kSettingsPowercuffEnabled)
                                           ? @"Deprecated" : @"System"
                                     symbolName:@"bolt.slash.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsPowercuffEnabled
                                          isNew:NO];
        powercuff.settingsSection = kSecPowercuff;

        // Manual tool (DirectTool), like OTA Updates: nothing to install or
        // keep applied. The CarPlay process starts for every connection, so
        // the lift is a one-time action per connection.
        Package *carPlayWithoutSiri = [[Package alloc] initWithIdentifier:@"com.darksword.carplay-without-siri"
                                           name:@"CarPlay without Siri"
                               shortDescription:catalog_blocked_short(@"Use CarPlay while Siri is turned off", ios27_unavailable_section(kSecCarPlay))
                                longDescription:catalog_blocked_long(@"Since iOS 18, CarPlay shows \"CarPlay Not Available — To use CarPlay, enable Siri\" while Siri is off. That screen is drawn by the iPhone itself; this lifts it, and Siri stays off.\n\nThis is a manual tool, not a queued package. CarPlay restarts with every connection, so the lift is done once per connection, while the car is connected: tap Lift CarPlay Lock-out under Open Controls, use the \"CarPlay\" Control Center button, the \"CarPlay without Siri\" Shortcuts action (e.g. in a \"When CarPlay connects\" automation, set to run immediately), or a cyanide://carplay link. It needs kernel access from an earlier Run; without a car connected it does nothing.\n\nThe car's voice button does nothing while Siri is off. Not tested in many cars yet: if it doesn't work, send the Log right after applying.", ios27_unavailable_section(kSecCarPlay))
                                        version:version
                                         author:@"kolbicz"
                                       category:@"System"
                                     symbolName:@"car.fill"
                                           kind:PackageInstallKindDirectTool
                                     enabledKey:nil
                                          isNew:YES];
        carPlayWithoutSiri.settingsSection = kSecCarPlay;

        Package *axon = [[Package alloc] initWithIdentifier:@"com.darksword.axonlite"
                                           name:@"Axon Lite"
                               shortDescription:catalog_blocked_short(@"Group Notification Center requests by app", ios27_unavailable_key(kSettingsAxonLiteEnabled))
                                longDescription:catalog_blocked_long(@"Groups visible Notification Center requests by app in a SpringBoard overlay and filters duplicates while Cyanide keeps the RemoteCall session alive.\n\nNo extra configuration; the tweak's settings page explains the live-session behaviour.", ios27_unavailable_key(kSettingsAxonLiteEnabled))
                                        version:version
                                         author:@"zeroxjf"
                                       category:@"SpringBoard"
                                     symbolName:@"bell.badge.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsAxonLiteEnabled
                                          isNew:NO];
        axon.settingsSection = kSecAxonLite;
        axon.unstableWarning = @"⚠️ Experimental: work-in-progress. Expect SpringBoard crashes, dropped notifications, layout glitches, and breakage between Cyanide builds. Don't rely on it for anything important.";

        // Gravity Lite had a Settings section, an enabled key, apply in the
        // run actions and a cleanup/stop entry, but no Installer package:
        // it could only be activated from its Settings page and never
        // entered the queue. Package parity with Axon Lite; queue commit
        // flips GravityLiteEnabled and the scoped run applies/stops it
        // through the existing wiring. Not iOS27-blocked (no entry in
        // ios27_availability), so no unavailable label.
        Package *gravityLite = [[Package alloc] initWithIdentifier:@"com.darksword.gravitylite"
                                           name:@"Gravity Lite"
                               shortDescription:@"Home-screen icons fall with physics"
                                longDescription:@"Applies UIDynamicAnimator physics to home-screen and dock icons: gravity, collisions, bounce and friction, steered by tilting the device, with shake pulses and an explosion button.\n\nConfigure strength, bounce, friction, resistance, Dock/widget inclusion and shake in the tweak's settings. Deactivate here or on its Settings page; use Restore Icon Layout there if icons stay displaced after deactivating.\n\nCore port of Julio Verne's classic Gravity tweak."
                                        version:version
                                         author:@"Julio Verne (concept) / Cyanide"
                                       category:@"Beta"
                                     symbolName:@"arrow.down.to.line"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsGravityLiteEnabled
                                          isNew:YES];
        gravityLite.settingsSection = kSecGravityLite;
        gravityLite.unstableWarning = @"Beta: physics runs while Cyanide keeps the SpringBoard session alive. If icons stay displaced after deactivating, use Restore Icon Layout in the tweak's settings.";

#if CYANIDE_EXPERIMENTAL_TWEAKS_AVAILABLE



        Package *stageStrip = [[Package alloc] initWithIdentifier:@"com.darksword.stagestrip"
                                           name:@"Dynamic Stage Lite"
                               shortDescription:catalog_blocked_short(@"Two floating app windows, iPad-style", ios27_unavailable_key(kSettingsStageStripEnabled))
                                longDescription:
            catalog_blocked_long(@"Run two apps as floating, resizable windows on top of SpringBoard.\n\n"
            @"Based on Dynamic Stage by tomt000 — the original Stage Manager-for-iPhone tweak. Dynamic Stage Lite is an independent, RemoteCall-only re-implementation of the split-view + scene-hosting design; no original tweak code or assets are reused. Go check out tomt000's full version on Havoc.\n\n"
            @"How to use:\n"
            @"• Tap the dot in the bottom-right corner of the screen to open the picker.\n"
            @"• Tap two apps to launch them side-by-side.\n"
            @"• Drag the top bar to move; drag any corner to resize.\n"
            @"• X in the top-left of a window closes it.\n"
            @"• Gear in the picker tray jumps back to Cyanide settings.\n\n"
            @"First Run is slow. The picker has to enumerate every installed app over RemoteCall and build a tile per app — expect 1-2 minutes on a fresh install. Re-Runs reuse the cache and are fast.\n\n"
            @"Rough edges:\n"
            @"• Touch routing into hosted apps isn't wired — windows are for viewing/switching, not scrolling or typing.\n"
            @"• Auto-close on full-screen launch is not yet hooked up; close manually with the X.\n"
            @"• Gestures may stutter while the App Library is still filling in.", ios27_unavailable_key(kSettingsStageStripEnabled))
                                        version:version
                                         author:@"zeroxjf"
                                       category:@"Beta"
                                     symbolName:@"sidebar.left"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsStageStripEnabled
                                          isNew:NO];
        stageStrip.settingsSection = kSecStageStrip;
        stageStrip.unstableWarning = @"Beta / unstable: First Run takes 1-2 minutes because the picker enumerates every installed app and builds a tile per app. Re-Runs are fast. Touch routing into hosted windows isn't wired yet, so scrolling/typing inside a floating window may not work.";
#endif

        Package *locationSim = [[Package alloc] initWithIdentifier:@"com.darksword.locationsim"
                                           name:@"Location Simulator"
                               shortDescription:catalog_blocked_short(@"CoreLocation static point simulation", ios27_unavailable_section(kSecLocationSim))
                                longDescription:catalog_blocked_long(@"Spoofs the device's GPS location via Apple's CLSimulationManager. Requires Apple Maps installed and set up — Maps is the RemoteCall host process that drives the simulation.\n\nThis is a manual tool, not an installable package. Open Controls, choose a target, then use Simulate Current Target or Restore Real Location. Each run opens the activity log and marks completion when the request returns. Reset may take a few minutes and may require a reboot plus extra wait time.\n\nSettings exposes the current target plus altitude and accuracy. v1 is static-point only; route playback and alternate daemon hosts are next.\n\nNot all apps respect the simulated location. Apps that use their own location validation or additional signals may ignore it.\n\nCredits: kolbicz provided the GPS spoofer RemoteCall/CLSimulationManager prototype this is based on. ezzuldinSt's LSpoof provided the app-side CLLocationManager spoofing, picker, bookmarks, and route-simulation reference.\n\nSystem-behavior warning: simulated locations can affect more than maps. Features tied to location, including time zone, date/time behavior, weather, automation, reminders, and service checks, may behave unexpectedly. Only use this if you know what you're doing.\n\nLegal and service-use note: simulated locations may violate app terms, platform rules, game rules, ride-share or delivery policies, or local law depending on how they are used. Use only where you have permission. You are responsible for your use and apply or restore this tweak at your own risk.", ios27_unavailable_section(kSecLocationSim))
                                        version:version
                                         author:@"zeroxjf, kolbicz, ezzuldinSt"
                                       category:@"System"
                                     symbolName:@"location.fill"
                                           kind:PackageInstallKindDirectTool
                                     enabledKey:nil
                                          isNew:NO];
        locationSim.settingsSection = kSecLocationSim;
        locationSim.experimental = NO;
        locationSim.unstableWarning = @"Beta: requires Apple Maps installed and set up. Changes CoreLocation's active simulation state — may affect time zone, date/time, and other location-tied behavior. Some apps and services prohibit or detect simulated locations. Only use this if you know what you're doing.";

        // Standalone icon theme engine (themer.m). Queue/detail already
        // special-case com.darksword.themer (theme must be selected first);
        // without this catalog entry ThemerEnabled could never be set YES
        // and the engine was only reachable through SnowBoard Lite. The two
        // share one stop (disabling either unthems all), so PackageQueue
        // refuses to queue one while the other is installed/queued.
        Package *themer = [[Package alloc] initWithIdentifier:@"com.darksword.themer"
                                           name:@"Icon Theme Engine"
                               shortDescription:@"Per-bundle PNG icon themes"
                                longDescription:@"Replaces each app icon with a PNG matched on bundle ID, from the bundled iOS 6 theme or a custom theme you import (a folder of <bundleID>.png files, or a binary plist mapping bundle IDs to PNG data).\n\nChoose or import a theme in the tweak's settings first, then activate here to queue it. SnowBoard Lite is the SnowBoard/IconBundles importer for the same engine; the two cannot be active at once, and deactivating either removes the theme.\n\nApplied in memory: a respring undoes it until the next Cyanide run."
                                        version:version
                                         author:@"Cyanide"
                                       category:@"Theming"
                                     symbolName:@"paintpalette.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsThemerEnabled
                                          isNew:NO];
        themer.settingsSection = kSecThemer;
        themer.unstableWarning = @"Preview: select or import a theme before applying. Cannot run together with SnowBoard Lite.";

        Package *snowboardLite = [[Package alloc] initWithIdentifier:@"com.darksword.snowboardlite"
                                           name:@"SnowBoard Lite"
                               shortDescription:@"Local SnowBoard-style icon themes"
                                longDescription:@"Imports SnowBoard/IconBundles themes into a local library and applies the selected theme through Cyanide's icon replacement pipeline. Supports the bundled iOS 6 theme and local folder imports.\n\nSnowBoard Lite is the main icon-theme entry point in Cyanide.\n\nPorted from d1y/cyanide-ios."
                                        version:version
                                         author:@"d1y"
                                       category:@"Theming"
                                     symbolName:@"square.stack.3d.up.fill"
                                          kind:PackageInstallKindToggle
                                     enabledKey:kSettingsSnowBoardLiteEnabled
                                          isNew:NO];
        snowboardLite.settingsSection = kSecSnowBoardLite;
        snowboardLite.unstableWarning = @"Preview: import or select a SnowBoard Lite theme before applying.";

        Package *liveWP = [[Package alloc] initWithIdentifier:@"com.darksword.livewp"
                                           name:@"LiveWP"
                               shortDescription:@"Video wallpaper for Home and Lock Screen"
                                longDescription:@"Plays a selected MP4/MOV/M4V video behind SpringBoard's home and lock screen windows while Cyanide keeps the RemoteCall session alive.\n\nPorted from d1y/cyanide-ios."
                                        version:version
                                         author:@"d1y"
                                       category:@"Theming"
                                     symbolName:@"play.rectangle.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsLiveWPEnabled
                                          isNew:NO];
        liveWP.settingsSection = kSecLiveWP;

        Package *layoutExtras = [[Package alloc] initWithIdentifier:@"com.darksword.layoutextras"
                                           name:@"Home Layout Extras"
                               shortDescription:@"Extra home/dock padding and per-icon scaling"
                                longDescription:@"Adds extra padding around the home grid and the dock, and scales icons up or down. Stacks on top of SBCustomizer.\n\nDial in left/right/top/bottom padding for the home screen, horizontal padding for the dock, and home/dock icon scale in the Settings tab. Defaults match stock (zero padding, 100% scale).\n\nApplied at Run; not persisted across respring.\n\niOS 18: mutates the SBIconController layout configuration directly (upstream kolbicz path).\niOS 26: walks the live SBIconListView/SBIconView hierarchy and adjusts frames + iconImageInfo per icon (the iOS 26 layout class is read-only). One-shot at Run on iOS 26 — rotation/page swipe may force iOS 26's auto-layout to re-fit, so re-Run if that happens."
                                        version:version
                                         author:@"kolbicz"
                                      category:@"Home Screen"
                                     symbolName:@"square.dashed.inset.filled"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsLayoutExtrasEnabled
                                          isNew:NO];
        layoutExtras.settingsSection = kSecLayoutExtras;
        NSInteger iosMajor = [[NSProcessInfo processInfo] operatingSystemVersion].majorVersion;
        if (iosMajor >= 26) {
            layoutExtras.knownIssues = @[
                @"iOS 26: layout may reset after rotation or page swipe. Re-run to reapply.",
            ];
        }

        Package *appSwitcherGrid = [[Package alloc] initWithIdentifier:@"com.darksword.appswitchergrid"
                                           name:@"App Switcher Grid"
                               shortDescription:@"Grid-style app switcher"
                                longDescription:@"Applies a runtime SpringBoard method patch that makes the app switcher use grid/deck style.\n\nThis does not write system files. A respring restores the stock app switcher. If you respring after Hide Home Bar, run App Switcher Grid again because respring resets this live SpringBoard patch.\n\nPorted from d1y/cyanide-ios."
                                        version:version
                                         author:@"rooootdev"
                                       category:@"SpringBoard"
                                     symbolName:@"square.grid.2x2.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsAppSwitcherGridEnabled
                                          isNew:NO];
        appSwitcherGrid.settingsSection = kSecAppSwitcherGrid;
        appSwitcherGrid.unstableWarning = @"Beta: patches SpringBoard runtime methods in memory. Respring restores stock, but unsupported builds may glitch the app switcher or crash SpringBoard. Re-run after any respring.";

        Package *floatingDock = [[Package alloc] initWithIdentifier:@"com.darksword.floatingdock"
                                           name:@"iPad Dock"
                               shortDescription:@"iPad-style Dock with App Library"
                                longDescription:@"Turns the Dock into SpringBoard's own iPad-style Dock, including the App Library button, for the current SpringBoard session.\n\nWrites no system files. Turning it off brings the stock Dock back; so does a respring. Works together with Disable App Library: the App Library is then only in the Dock.\n\nPorted from hxhlb/cyanide."
                                        version:version
                                         author:@"Banana"
                                       category:@"SpringBoard"
                                     symbolName:@"dock.rectangle"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsFloatingDockEnabled
                                          isNew:YES];
        floatingDock.settingsSection = kSecFloatingDock;
        floatingDock.unstableWarning = @"Uses SpringBoard's private Dock controllers in memory. If the Dock looks wrong, turn it off or respring.";

        Package *lockedPreviews = [[Package alloc] initWithIdentifier:@"com.darksword.locked-previews"
                                           name:@"Locked App Previews"
                               shortDescription:@"Notification previews for Face ID-locked apps"
                                longDescription:@"Apps locked with \"Require Face ID\" (iOS 18) show their notifications without content, whatever the preview setting says. This lets the normal preview setting apply to them again: Always, When Unlocked or Never, per app or globally. Opening a locked app still asks for Face ID.\n\nThe restored setting is saved by iOS and stays after a respring. Turning this off hides the previews of locked apps again. iOS 18 and later."
                                        version:version
                                         author:@"kolbicz"
                                       category:@"SpringBoard"
                                     symbolName:@"lock.rectangle.stack"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsLockedPreviewsEnabled
                                          isNew:YES];

        Package *autoClose = [[Package alloc] initWithIdentifier:@"com.darksword.switcher-autoclose"
                                           name:@"Auto-Close Switcher Cards"
                               shortDescription:@"Remove an app's switcher card when it quits"
                                longDescription:@"When one of the apps you choose quits, SpringBoard removes its App Switcher card, as if you had swiped it away. It works for any app: the card goes as soon as the app's process ends, whether it quits on its own, crashes or is closed by iOS. Apps that are only in the background keep their card.\n\nUseful for apps that open another app and quit, for example a push receiver that opens a chat, which otherwise leave an empty card behind after every use.\n\nChoose the apps in the tweak's settings. Applied in memory: a respring undoes it until the next Cyanide run."
                                        version:version
                                         author:@"kolbicz"
                                       category:@"SpringBoard"
                                     symbolName:@"rectangle.stack.badge.minus"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsSwitcherAutoCloseEnabled
                                          isNew:YES];
        autoClose.settingsSection = kSecSwitcherAutoClose;


        Package *lockGlyph = [[Package alloc] initWithIdentifier:@"com.darksword.lockglyph"
                                           name:@"LockGlyph"
                               shortDescription:@"Apple Pay-style lock glyph, your own media"
                                longDescription:@"Replaces the lock screen glyph with an Apple Pay-style animation: scanning pulse, success checkmark, failure mark, optional sound.\n\nEvery state (idle, scanning, success, failure) can use your own media instead: a still image, an animated GIF/APNG, a folder of frame images (frame001.png...), or a video (mp4/mov). Size, position, opacity, speed and looping are adjustable. Configure it in the tweak's settings.\n\nInspired by the classic LockGlyph/LockGlyphX by Evangelos Petousis (MIT); reimplemented for Cyanide's RemoteCall model, no upstream code copied. Applied in memory: a respring undoes it until the next Cyanide run."
                                        version:version
                                         author:@"Evangelos Petousis (concept) / Cyanide"
                                       category:@"Lock Screen"
                                     symbolName:@"lock.circle.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsLockGlyphEnabled
                                          isNew:YES];
        lockGlyph.settingsSection = kSecLockGlyph;

        Package *sbInternal = [[Package alloc] initWithIdentifier:@"com.darksword.sb-internal-settings"
                                           name:@"SB Internal Settings"
                               shortDescription:@"SpringBoard's internal prototype settings"
                                longDescription:@"Shows SpringBoard's own internal/prototype settings UI (SBPrototypeController + PTUISettingsController, present in the iOS 27 SpringBoard binary), including per-domain settings such as App Switcher, Home Gesture and Idle Timer.\n\nThis is the real SpringBoard settings surface, not a MobileGestalt flag. Applied in memory: disable the tweak or respring to hide it."
                                        version:version
                                         author:@"Cyanide"
                                       category:@"SpringBoard"
                                     symbolName:@"wrench.and.screwdriver.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsSBInternalSettingsEnabled
                                          isNew:YES];
        sbInternal.settingsSection = kSecSBInternal;


        Package *mascot = [[Package alloc] initWithIdentifier:@"com.darksword.mascot"
                                           name:@"Mascot"
                               shortDescription:@"A 3D mascot that lives on your screen"
                                longDescription:@"An original 3D mascot walks along the bottom of your screen — home screen, lock screen and inside apps. Tap it to make it jump.\n\nReplace it with your own 3D model (.glb, .gltf, .scn, .dae, .obj, .usdz) from Files, and adjust size, speed and height in the tweak's settings. Rendering pauses while the screen is dimmed. Applied in memory: a respring sends it home until the next Cyanide run."
                                        version:version
                                         author:@"Cyanide"
                                       category:@"SpringBoard"
                                     symbolName:@"pawprint.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsMascotEnabled
                                          isNew:YES];
        mascot.settingsSection = kSecMascot;

        // Custom tweaks follow the original Cyanide wiring: Activate /
        // Deactivate here (through the queue), configuration only in
        // Settings. They used to live only as Settings master toggles /
        // immediate-run buttons, so they never entered the queue.
        Package *shyLabels = [[Package alloc] initWithIdentifier:@"com.darksword.shylabels"
                                           name:@"ShyLabels"
                               shortDescription:@"Icon labels hide while you are not scrolling"
                                longDescription:@"Icon labels hide after scrolling stops and reappear while you scroll.\n\nConfigure hide delay, fade duration and Dock labels in the tweak's settings. Do not combine with CozyBadges label hiding or SBCustomizer Hide Labels.\n\nOriginal tweak by NoisyFlake (MIT License), reimplemented for Cyanide's RemoteCall model."
                                        version:version
                                         author:@"NoisyFlake (concept) / Cyanide"
                                       category:@"Home Screen"
                                     symbolName:@"eye.slash.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsShyLabelsEnabled
                                          isNew:YES];
        shyLabels.settingsSection = kSecShyLabels;

        Package *cozyBadges = [[Package alloc] initWithIdentifier:@"com.darksword.cozybadges"
                                           name:@"CozyBadges"
                               shortDescription:@"Badges become a label pill"
                                longDescription:@"Replaces badges with a label pill like \u201c3 notifications\u201d, colored from the app icon.\n\nConfigure label hiding, Dock behaviour, pill/text colors, corner radius and font size in the tweak's settings.\n\nOriginal tweak by NoisyFlake (MIT License), reimplemented for Cyanide's RemoteCall model."
                                        version:version
                                         author:@"NoisyFlake (concept) / Cyanide"
                                       category:@"Home Screen"
                                     symbolName:@"app.badge.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsCozyBadgesEnabled
                                          isNew:YES];
        cozyBadges.settingsSection = kSecCozyBadges;

        Package *stageManager = [[Package alloc] initWithIdentifier:@"com.darksword.stage-manager"
                                           name:@"Stage Manager"
                               shortDescription:@"Windowed Apps / Stage Manager on iPhone"
                                longDescription:@"Stock multitasking modes on iPhone, at iPhone aspect ratio: Windowed Apps (free windows, traffic-light controls) or Stage Manager (automatic stages, strip + dock), with Split View and Slide Over arrangements inside them.\n\nChoose the mode and Slide Over in the tweak's settings first; those are configuration only. Activate here to queue it, then commit the queue to apply. Deactivate restores the originals. Device class and Phone idiom are never rewritten."
                                        version:version
                                         author:@"Cyanide"
                                       category:@"SpringBoard"
                                     symbolName:@"rectangle.3.group.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsStageManagerPersistent
                                          isNew:YES];
        stageManager.settingsSection = kSecStageManager;

        // One-shot custom tools are DirectTools, like upstream's CarPlay
        // without Siri / Location Simulator: visible in the Installer,
        // "Open Controls" goes to their Settings section, and they are
        // never queued (nothing to keep applied). Their targets are
        // daemons reached through SpringBoard as broker today
        // (CommCenter, ScreenTimeAgent); see QUEUE-UI-TARGET-REWIRE.md.
        Package *networkTool = [[Package alloc] initWithIdentifier:@"com.darksword.network-tool"
                                           name:@"Network Speed / Cellular"
                               shortDescription:@"TTL, TCP sysctls and 5G data modes"
                                longDescription:@"Manual tool, not a queued package. TTL/hop-limit and TCP sysctls are written with per-key errno and readback logging, originals saved for Restore. Data modes and 5G Standalone go through CoreTelephony to CommCenter. Carrier behaviour is measured, never claimed.\n\nOpen Controls to probe or apply an action."
                                        version:version
                                         author:@"Cyanide"
                                       category:@"System"
                                     symbolName:@"antenna.radiowaves.left.and.right"
                                           kind:PackageInstallKindDirectTool
                                     enabledKey:nil
                                          isNew:YES];
        networkTool.settingsSection = kSecNetwork;

        Package *screenTimeTool = [[Package alloc] initWithIdentifier:@"com.darksword.screen-time-tool"
                                           name:@"Screen Time"
                               shortDescription:@"Read and change this device's Screen Time"
                                longDescription:@"Manual tool, not a queued package. Real Screen Time state lives in the ScreenTimeAgent daemons; changes go through Apple's synchronous client APIs and are verified by readback. Passcode actions ask first and never store or log the passcode.\n\nOpen Controls to read or change settings."
                                        version:version
                                         author:@"Cyanide"
                                       category:@"System"
                                     symbolName:@"hourglass"
                                           kind:PackageInstallKindDirectTool
                                     enabledKey:nil
                                          isNew:YES];
        screenTimeTool.settingsSection = kSecScreenTime;

        Package *controlCenterTool = [[Package alloc] initWithIdentifier:@"com.darksword.control-center-tool"
                                           name:@"Control Center"
                               shortDescription:@"Present or dismiss Control Center"
                                longDescription:@"Manual tool, not a queued package. Presents or dismisses Control Center on request.\n\nOpen Controls to use it."
                                        version:version
                                         author:@"Cyanide"
                                       category:@"System"
                                     symbolName:@"switch.2"
                                           kind:PackageInstallKindDirectTool
                                     enabledKey:nil
                                          isNew:YES];
        controlCenterTool.settingsSection = kSecControlCenter;

        Package *quickLoader = [[Package alloc] initWithIdentifier:@"com.darksword.quickloader"
                                           name:@"QuickLoader"
                               shortDescription:catalog_blocked_short(@"Executes custom .js code", ios27_unavailable_key(kSettingsQuickLoaderEnabled))
                                longDescription:catalog_blocked_long(@"Select a local JavaScript file from Files, configure any declared parameters, and run it through Cyanide's SpringBoard RemoteCall bridge.\n\nOnly run scripts you trust. JavaScript tweaks can send private SpringBoard messages and destabilize the device if the script is buggy.", ios27_unavailable_key(kSettingsQuickLoaderEnabled))
                                        version:@"1.0"
                                         author:@"Iggy05"
                                       category:@"SpringBoard"
                                     symbolName:@"bolt.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsQuickLoaderEnabled
                                          isNew:NO];
        quickLoader.settingsSection = kSecQuickLoader;
        quickLoader.unstableWarning = @"Runs user-selected JavaScript with access to Cyanide's RemoteCall helpers. Only use scripts you trust; bad scripts can crash SpringBoard.";

#if CYANIDE_EXPERIMENTAL_TWEAKS_AVAILABLE
        Package *fastLockXLite = [[Package alloc] initWithIdentifier:@"com.darksword.fastlockx-lite"
                                           name:@"FastLockX Lite"
                               shortDescription:@"Face ID retry + unlock controls"
                                longDescription:@"RemoteCall-only port of the usable FastLockX primitives recovered from the iOS 15 tweak by Artem Kasper.\n\nCredits: original FastLockX by Artem Kasper; Cyanide FastLockX Lite port by zeroxjf.\n\nIt can pulse SpringBoard's biometric retry path, ask the iOS 26 biometric coordinator to start a Mesa/Face ID unlock, and send the original Lock Screen unlock request as a fallback. Installing it through Apply Tweaks keeps those retry/unlock requests armed with SpringBoard timers so pickup-to-unlock can work after Cyanide closes. The pulse loop pauses again after unlock.\n\nUse Disable, Clean Up, or a respring to stop the timers."
                                        version:version
                                         author:@"Artem Kasper / zeroxjf"
                                       category:@"Beta"
                                     symbolName:@"lock.open.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsFastLockXLiteEnabled
                                          isNew:NO];
        fastLockXLite.settingsSection = kSecFastLockXLite;
        fastLockXLite.unstableWarning = @"Beta / unstable: sends private SpringBoard lock-screen and biometric-resource messages. Always On runs SpringBoard timers while the device is locked, so disable it or respring if Face ID feels noisy or unstable.";
#endif

        Package *disableAppLibrary = [[Package alloc] initWithIdentifier:@"com.darksword.disable-app-library"
                                           name:@"Disable App Library"
                               shortDescription:@"Remove the App Library page"
                                longDescription:@"Removes the App Library page that sits past your last home-screen page. Swiping past the last page becomes a no-op.\n\nWorks on iOS 17 and later."
                                        version:@"1.1"
                                         author:@"kolbicz"
                                       category:@"SpringBoard"
                                     symbolName:@"square.grid.2x2.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsDSDisableAppLibrary
                                          isNew:NO];

        // One-shot tweaks are not packages: they write a file or setting once and
        // have nothing to keep applied, so they live only in Settings › Tweaks
        // (Lock Screen Duration, Automation Banners, Passcode Style, OTA Updates,
        // Watch Pairing, Call Recording Sound, Hide Home Bar).
        list = @[
            statBar,
            nsBar,
            niceBarLite,
            sbc,
            layoutExtras,
            powercuff,

            disableAppLibrary,

            [[Package alloc] initWithIdentifier:@"com.darksword.disable-icon-flyin"
                                           name:@"Disable Icon Fly-In"
                               shortDescription:@"Skip the icon spring animation"
                                longDescription:@"Skips the spring animation that plays when home screen icons appear after unlock or app switch. Icons just appear in their final position."
                                        version:version
                                         author:@"kolbicz"
                                       category:@"SpringBoard"
                                     symbolName:@"sparkles"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsDSDisableIconFlyIn
                                          isNew:NO],

            [[Package alloc] initWithIdentifier:@"com.lara.springboard-tools"
                                           name:@"SpringBoard Tools"
                               shortDescription:catalog_blocked_short(@"Your dock, folder and Control Center look", ios27_unavailable_key(kSettingsSBToolsWithTweaks))
                                longDescription:catalog_blocked_long(@"Applies the look set in Settings → Lara → SpringBoard Tools (dock, folders, Control Center, notifications, app switcher) together with the other tweaks, so it comes back with Apply Tweaks after a respring.", ios27_unavailable_key(kSettingsSBToolsWithTweaks))
                                        version:version
                                         author:@"kolbicz"
                                       category:@"SpringBoard"
                                     symbolName:@"dock.rectangle"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsSBToolsWithTweaks
                                          isNew:YES],

            [[Package alloc] initWithIdentifier:@"com.darksword.hide-new-app-dots"
                                           name:@"Hide New App Dots"
                               shortDescription:@"No blue dot next to new or updated apps"
                                longDescription:@"Removes the blue dot iOS shows next to the names of newly installed and recently updated apps, and keeps new ones from appearing until the next respring."
                                        version:version
                                         author:@"kolbicz"
                                       category:@"SpringBoard"
                                     symbolName:@"circle.slash"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsDSHideNewAppDots
                                          isNew:YES],

            [[Package alloc] initWithIdentifier:@"com.darksword.hide-dock-background"
                                           name:@"Hide Dock Background"
                               shortDescription:@"No glass or blur behind the Dock icons"
                                longDescription:@"Hides the bar behind the Dock icons, so they sit directly on the wallpaper. The icons and their layout stay as they are. Turn it off to bring the bar back; a respring also does."
                                        version:version
                                         author:@"kolbicz"
                                       category:@"SpringBoard"
                                     symbolName:@"dock.rectangle"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsDSHideDockBackground
                                          isNew:YES],

            [[Package alloc] initWithIdentifier:@"com.darksword.hide-page-dots"
                                           name:@"Hide Page Dots"
                               shortDescription:@"No page dots on the Home Screen"
                                longDescription:@"Hides the row of dots above the Dock that shows which Home Screen page you are on. The Search button, if you use it, stays. Tapping or swiping where the dots were still works, for example to move quickly through your pages. Dots inside folders stay. Turn it off to bring the dots back; a respring also does."
                                        version:version
                                         author:@"kolbicz"
                                       category:@"SpringBoard"
                                     symbolName:@"ellipsis"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsDSHidePageDots
                                          isNew:YES],

            [[Package alloc] initWithIdentifier:@"com.darksword.zero-wake-animation"
                                           name:@"Zero Wake Animation"
                               shortDescription:@"Snap on instantly when waking"
                                longDescription:@"Removes the fade-in animation when waking the display. The screen pops on at full brightness immediately."
                                        version:version
                                         author:@"kolbicz"
                                       category:@"SpringBoard"
                                     symbolName:@"moon.zzz.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsDSZeroWakeAnimation
                                          isNew:NO],

            [[Package alloc] initWithIdentifier:@"com.darksword.zero-backlight-fade"
                                           name:@"Zero Backlight Fade"
                               shortDescription:@"Instant lock/unlock backlight"
                                longDescription:@"Cuts the backlight fade duration to zero so the display switches on or off instantly on lock and unlock."
                                        version:version
                                         author:@"kolbicz"
                                       category:@"SpringBoard"
                                     symbolName:@"sun.max.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsDSZeroBacklightFade
                                          isNew:NO],

            [[Package alloc] initWithIdentifier:@"com.darksword.double-tap-to-lock"
                                           name:@"Double-Tap to Lock"
                               shortDescription:@"Lock with a wallpaper double-tap"
                                longDescription:@"Double-tap an empty area of the Home Screen or Lock Screen background to lock the device. Version 1.1 excludes icons and the passcode screen, fixing accidental locks while opening apps or entering a passcode."
                                        version:@"1.1"
                                         author:@"kolbicz"
                                       category:@"SpringBoard"
                                     symbolName:@"hand.tap.fill"
                                           kind:PackageInstallKindToggle
                                     enabledKey:kSettingsDSDoubleTapToLock
                                          isNew:NO],

            ({
                Package *drag = [[Package alloc] initWithIdentifier:@"com.darksword.drag-coefficient"
                                                               name:@"Drag Coefficient"
                                                   shortDescription:@"Custom SpringBoard animation speed multiplier"
                                                    longDescription:@"Overrides _UIAnimationDragCoefficient in SpringBoard to make all UIKit spring animations faster or slower.\n\nSet the coefficient in the Drag Coefficient settings panel. 50% = 0.50× (2× faster), 25% = 0.25× (4× faster), 100% = stock.\n\nOriginally from kolbicz/DarkSword-Tweaks."
                                                            version:@"1.1"
                                                             author:@"kolbicz"
                                                           category:@"SpringBoard"
                                                         symbolName:@"dial.medium.fill"
                                                               kind:PackageInstallKindToggle
                                                         enabledKey:kSettingsDSDragCoefficientEnabled
                                                              isNew:NO];
                drag.settingsSection = kSecDragCoefficient;
                drag;
            }),


            // Higher-risk/manual packages last so their warnings sit below core tweaks.
#if CYANIDE_EXPERIMENTAL_TWEAKS_AVAILABLE
#endif
            axon,
            gravityLite,
#if CYANIDE_EXPERIMENTAL_TWEAKS_AVAILABLE
            stageStrip,
            fastLockXLite,
#endif
            locationSim,
            themer,
            snowboardLite,
            liveWP,
            appSwitcherGrid,
            floatingDock,
            lockedPreviews,
            autoClose,
            lockGlyph,
            sbInternal,
            mascot,
            shyLabels,
            cozyBadges,
            stageManager,
            networkTool,
            screenTimeTool,
            controlCenterTool,
            carPlayWithoutSiri,
            quickLoader,
        ];
        for (Package *pkg in list) {
            NSString *reason = catalog_ios27_reason(pkg);
            if (!reason) continue;
            if ([pkg.identifier isEqualToString:@"com.darksword.powercuff"]) {
                reason = kPowercuffDeprecatedReason;
            }
            pkg.installDisabledReason = reason;
            // Banner on the package page; keep any beta/experimental
            // warning the package already carried instead of replacing it.
            pkg.unstableWarning = pkg.unstableWarning.length &&
                    ![pkg.unstableWarning isEqualToString:reason]
                ? [NSString stringWithFormat:@"%@\n\n%@", reason, pkg.unstableWarning]
                : reason;
        }
    });
    NSArray<Package *> *repoPackages = [self repoPackages];
    if (repoPackages.count == 0) return list;
    return [list arrayByAddingObjectsFromArray:repoPackages];
}

+ (NSArray<NSString *> *)categoriesInOrder
{
    NSArray<NSString *> *preferred = @[
        @"In Development",
        @"Beta",
        @"Experimental",
        @"Status Bar",
        @"Home Screen",
        @"Theming",
        @"SpringBoard",
        @"System",
        @"JavaScript Tweaks",
    ];
    NSMutableArray<NSString *> *all = [NSMutableArray array];
    for (Package *p in [self allPackages]) {
        if (![all containsObject:p.category]) [all addObject:p.category];
    }
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (NSString *cat in preferred) {
        if ([all containsObject:cat]) [order addObject:cat];
    }
    for (NSString *cat in all) {
        if (![order containsObject:cat]) [order addObject:cat];
    }
    return order;
}

+ (NSDictionary<NSString *, NSArray<Package *> *> *)packagesByCategory
{
    NSMutableDictionary<NSString *, NSMutableArray<Package *> *> *buckets = [NSMutableDictionary dictionary];
    for (Package *p in [self allPackages]) {
        NSMutableArray<Package *> *bucket = buckets[p.category];
        if (!bucket) {
            bucket = [NSMutableArray array];
            buckets[p.category] = bucket;
        }
        [bucket addObject:p];
    }
    return buckets;
}

@end
