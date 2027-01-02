//
//  daemon_catalog.m
//

#import "daemon_catalog.h"
#import <errno.h>
#import <stdio.h>
#import <sys/sysctl.h>

@interface CYDaemonGroup ()
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic, copy) NSString *symbol;
@property (nonatomic, copy) NSArray<NSString *> *labels;
@property (nonatomic, copy) NSString *caution;
@property (nonatomic) BOOL advanced;
@end

@implementation CYDaemonGroup
@end

static CYDaemonGroup *group(NSString *identifier, NSString *title, NSString *symbol, NSString *summary,
                            NSString *caution, NSArray<NSString *> *labels)
{
    CYDaemonGroup *g = [CYDaemonGroup new];
    g.identifier = identifier;
    g.title = title;
    g.symbol = symbol;
    g.summary = summary;
    g.caution = caution;
    g.labels = labels;
    return g;
}

static CYDaemonGroup *advanced(NSString *identifier, NSString *title, NSString *symbol, NSString *summary,
                               NSString *caution, NSArray<NSString *> *labels)
{
    CYDaemonGroup *g = group(identifier, title, symbol, summary, caution, labels);
    g.advanced = YES;
    return g;
}

// The jetsam properties file launchd reads for this board. The device tree's
// target-type is "<board>AP" (D421AP); the file is named for <board>
// (com.apple.jetsamproperties.D421.plist).
static NSString *daemon_catalog_jetsam_properties_path(void)
{
    char raw[256] = {0};
    size_t rawLength = sizeof(raw) - 1;
    if (sysctlbyname("hw.targettype", raw, &rawLength, NULL, 0) != 0 || raw[0] == 0) {
        printf("[DAEMONS] hw.targettype unavailable (errno=%d); force-enabled jobs not known\n", errno);
        return nil;
    }
    NSString *target = [NSString stringWithUTF8String:raw] ?: @"";
    if (!target.length) return nil;
    NSMutableArray<NSString *> *candidates = [NSMutableArray arrayWithObject:target];
    if ([target hasSuffix:@"AP"] && target.length > 2) {
        [candidates insertObject:[target substringToIndex:target.length - 2] atIndex:0];
    }
    for (NSString *candidate in candidates) {
        NSString *path = [@"/System/Library/LaunchDaemons"
            stringByAppendingPathComponent:[NSString stringWithFormat:
                @"com.apple.jetsamproperties.%@.plist", candidate]];
        if ([NSFileManager.defaultManager isReadableFileAtPath:path]) return path;
    }
    printf("[DAEMONS] no readable jetsam properties for target %s; force-enabled jobs not known\n",
           target.UTF8String);
    return nil;
}

// The pure parser is separate so the tests can exercise it against a fixture.
// launchd reads the Daemon and XPCService Override dictionaries under
// Version4; DisableAllowed=false there means the job cannot be disabled.
static NSSet<NSString *> *daemon_catalog_force_enabled_labels_in_root(id root)
{
    NSMutableSet<NSString *> *set = [NSMutableSet set];
    if (![root isKindOfClass:NSDictionary.class]) return set;
    // The jetsam file can carry several schema versions; launchd uses the
    // newest one. Follow it rather than mixing in old versions' overrides.
    NSDictionary *current = nil;
    NSInteger currentVersion = 0;
    for (id versionKey in (NSDictionary *)root) {
        if (![versionKey isKindOfClass:NSString.class] || ![versionKey hasPrefix:@"Version"]) continue;
        NSInteger number = [[(NSString *)versionKey substringFromIndex:7] integerValue];
        id version = ((NSDictionary *)root)[versionKey];
        if (number > currentVersion && [version isKindOfClass:NSDictionary.class]) {
            currentVersion = number;
            current = version;
        }
    }
    if (!current) return set;
    for (NSString *kind in @[ @"Daemon", @"XPCService" ]) {
        id jobKind = current[kind];
        if (![jobKind isKindOfClass:NSDictionary.class]) continue;
        id override = ((NSDictionary *)jobKind)[@"Override"];
        if (![override isKindOfClass:NSDictionary.class]) continue;
        for (id label in (NSDictionary *)override) {
            if (![label isKindOfClass:NSString.class]) continue;
            id props = ((NSDictionary *)override)[label];
            if (![props isKindOfClass:NSDictionary.class]) continue;
            id allowed = ((NSDictionary *)props)[@"DisableAllowed"];
            if ([allowed isKindOfClass:NSNumber.class] && ![(NSNumber *)allowed boolValue])
                [set addObject:label];
        }
    }
    return [set copy];
}

// The set is fixed for the life of the process: launchd reads the file at
// bootstrap and so do we.
static NSSet<NSString *> *daemon_catalog_force_enabled_set(void)
{
    static NSSet<NSString *> *forceEnabled;
    static BOOL loaded;
    @synchronized (NSNull.null) {
        if (loaded) return forceEnabled;
        NSString *path = daemon_catalog_jetsam_properties_path();
        NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
        id root = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil] : nil;
        if ([root isKindOfClass:NSDictionary.class]) {
            forceEnabled = daemon_catalog_force_enabled_labels_in_root(root);
            loaded = YES;
            printf("[DAEMONS] %s: %lu force-enabled label(s) (DisableAllowed=false)\n",
                   path.lastPathComponent.UTF8String, (unsigned long)forceEnabled.count);
        } else if (!path) {
            forceEnabled = [NSSet set];
            loaded = YES;
            printf("[DAEMONS] no jetsam properties file; no force-enabled jobs\n");
        } else {
            // The file exists but could not be read. Do not cache that: a
            // later read (after sandbox access is available) may succeed.
            printf("[DAEMONS] jetsam properties %s unreadable; will retry\n", path.UTF8String);
            return [NSSet set];
        }
        return forceEnabled;
    }
}

NSArray<NSString *> *daemon_catalog_force_enabled_labels(void)
{
    return [daemon_catalog_force_enabled_set().allObjects
        sortedArrayUsingSelector:@selector(compare:)];
}

BOOL daemon_catalog_label_is_force_enabled(NSString *label)
{
    return [label isKindOfClass:NSString.class] &&
           [daemon_catalog_force_enabled_set() containsObject:label];
}

BOOL daemon_catalog_ota_disable_supported(void)
{
    for (CYDaemonGroup *g in daemon_catalog_groups()) {
        if (![g.identifier isEqualToString:@"ota"]) continue;
        for (NSString *label in g.labels) {
            if (daemon_catalog_label_is_force_enabled(label)) return NO;
        }
        return YES;
    }
    return NO;
}


// Extended daemon coverage: group/label list cross-checked against
// GoldenNugget Mobile (GoldensHQ/GoldenNugget-mobile,
// Nugget/Core/TweakCatalogDaemons.swift, itself generated from
// GoldenNugget's daemon tables) on 2027-01-02. Labels are facts; titles
// and summaries here are our own. Every entry is advanced: hidden behind
// "Show Advanced" unless currently disabled, in which case DaemonsView
// always shows it so a daemon stopped elsewhere can be switched back on
// here (enabling removes the disabled.plist entry). Labels already in
// the main catalog above, and legacy recovery-only labels, are omitted
// to avoid duplicates. Force-enabled (DisableAllowed=false) handling in
// daemon_catalog_change_is_allowed applies to these exactly as above:
// disabling is refused, enabling (cleanup) is always allowed.
static NSArray<CYDaemonGroup *> *daemon_catalog_extended_groups(void)
{
    static NSArray<CYDaemonGroup *> *groups;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // {identifier, title, comma-separated labels}
        NSArray<NSArray<NSString *> *> *rows = @[
        @[@"gn-news", @"Apple News Updates", @"com.apple.newsd"],
        @[@"gn-familysharing", @"Family Sharing Updates", @"com.apple.familynotificationd"],
        @[@"gn-videosubscriptions", @"TV Provider Sign-In Helper", @"com.apple.videosubscriptionsd"],
        @[@"gn-webbookmarks", @"Safari Bookmark Service", @"com.apple.webbookmarksd"],
        @[@"gn-wifilogging", @"Wi-Fi Problem Logs", @"com.apple.wifilogd"],
        @[@"gn-maps", @"Maps Background Service", @"com.apple.geod"],
        @[@"gn-safarisuggestions", @"Online Search Suggestions", @"com.apple.parsecd"],
        @[@"gn-reminders", @"Reminders Background Service", @"com.apple.reminderd"],
        @[@"gn-airplay", @"AirPlay Service", @"com.apple.airplay"],
        @[@"gn-gamekitservice", @"Game Services Helper", @"com.apple.gamekitservice"],
        @[@"gn-sidecar", @"Companion Display Helper", @"com.apple.sidecarcore"],
        @[@"gn-speechrecognition", @"Speech-to-Text Helper", @"com.apple.speechrecognition"],
        @[@"gn-mocklocation", @"Test Locations", @"com.apple.mocksynclocationd"],
        @[@"gn-shazam", @"Music Recognition", @"com.apple.shazamd"],
        @[@"gn-coreduet", @"Activity-Based Suggestions", @"com.apple.coreduetd"],
        @[@"gn-insight", @"Insight Helper", @"com.apple.insightd"],
        @[@"gn-mediaexperience", @"Playback Control Service", @"com.apple.mediaremoted"],
        @[@"gn-symptomsd", @"Network Health Reports", @"com.apple.symptomsd,com.apple.symptomsd-app"],
        @[@"gn-statisticaldiagnostic", @"Statistical Problem Reports", @"com.apple.StatisticalDiagnosticService"],
        @[@"gn-wirelessdiagnostics", @"Wireless Troubleshooting", @"com.apple.wirelessdiagnostics"],
        @[@"gn-duetheuristic", @"Background Scheduling Helper", @"com.apple.DuetHeuristic-BM,com.apple.DuetHeuristic-BM.Baseband"],
        @[@"gn-duetexpert", @"Activity Prediction Helper", @"com.apple.duetexpertd"],
        @[@"gn-triald", @"Apple Feature Trials", @"com.apple.triald"],
        @[@"gn-sociald", @"Social Account Helper", @"com.apple.sociald"],
        @[@"gn-appinstallationmetricsd", @"App Installation Reports", @"com.apple.AppInstallationMetrics"],
        @[@"gn-geoanalyticsd", @"Location Reports", @"com.apple.geoanalyticsd"],
        @[@"gn-hangtelemetryd", @"App Freeze Reports", @"com.apple.hangtelemetryd"],
        @[@"gn-fitnessintelligenced", @"Fitness Insights", @"com.apple.fitnessintelligenced"],
        @[@"gn-icloudsubscriptionoptimizerd", @"iCloud Subscription Helper", @"com.apple.icloudsubscriptionoptimizerd"],
        @[@"gn-gamepolicyd", @"Game Performance Management", @"com.apple.gamepolicyd"],
        @[@"gn-batteryintelligenced", @"Battery Analysis", @"com.apple.batteryintelligenced"],
        @[@"gn-anomalydetectiond", @"Unusual-Event Detection", @"com.apple.anomalydetectiond"],
        @[@"gn-callintelligenced", @"Smart Calling Features", @"com.apple.callintelligenced"],
        @[@"gn-appmanagedfeaturesd", @"Managed App Features", @"com.apple.appmanagedfeaturesd"],
        @[@"gn-appprotectiond", @"App Protection Helper", @"com.apple.appprotectiond"],
        @[@"gn-iconservicesagent", @"App Icons", @"com.apple.iconservices.iconservicesagent"],
        @[@"gn-biomesyncd", @"Activity Data Sync", @"com.apple.biomesyncd"],
        @[@"gn-eligibilityd", @"Feature Availability Checks", @"com.apple.eligibilityd"],
        @[@"gn-mlhostd", @"Background AI Tasks", @"com.apple.mlhostd"],
        @[@"gn-inboxupdaterd", @"Inbox Updater", @"com.apple.inboxupdaterd"],
        @[@"gn-visioncompaniond", @"Vision Companion Helper", @"com.apple.visioncompaniond"],
        @[@"gn-icloudmailagent", @"iCloud Mail Helper", @"com.apple.icloudmailagent"],
        @[@"gn-attributionkitd", @"Ad Download Measurement", @"com.apple.attributionkitd"],
        @[@"gn-wirelessinsightsd", @"Wireless Connection Reports", @"com.apple.wirelessinsightsd"],
        @[@"gn-axauditd", @"Accessibility Inspection", @"com.apple.accessibility.axAuditDaemon.deviceservice"],
        @[@"gn-bookdatastored", @"Books Library Data", @"com.apple.bookdatastored"],
        @[@"gn-bookassetd", @"Book Downloads", @"com.apple.bookassetd"],
        @[@"gn-calaccessd", @"Calendar Data Service", @"com.apple.calaccessd"],
        @[@"gn-callhistoryd", @"Recent Call History", @"com.apple.callhistoryd"],
        @[@"gn-chronod", @"Widget Refreshing", @"com.apple.chronod"],
        @[@"gn-cloudphotod", @"iCloud Photos Sync", @"com.apple.cloudphotod"],
        @[@"gn-donotdisturbd", @"Focus Mode", @"com.apple.donotdisturbd"],
        @[@"gn-photoanalysisd", @"Photo Content Analysis", @"com.apple.photoanalysisd"],
        @[@"gn-stickersd", @"Sticker Service", @"com.apple.stickersd"],
        @[@"gn-storekitd", @"In-App Purchases", @"com.apple.storekitd"],
        @[@"gn-appstorecomponentsd", @"App Store Helpers", @"com.apple.appstorecomponentsd"],
        @[@"gn-avatarsd", @"Memoji Service", @"com.apple.avatarsd"],
        @[@"gn-medialibraryd", @"Media Library Service", @"com.apple.medialibraryd"],
        @[@"gn-mediaartworkd", @"Album Cover Downloads", @"com.apple.mediaartworkd"],
        @[@"gn-liveactivitiesd", @"Live Activity Updates", @"com.apple.liveactivitiesd"],
        @[@"gn-contactsd", @"Contacts Service", @"com.apple.contactsd"],
        @[@"gn-postersyncd", @"Contact Poster Sync", @"com.apple.contacts.postersyncd"],
        @[@"gn-fileproviderd", @"Cloud File Access", @"com.apple.FileProvider"],
        @[@"gn-axremoted", @"Remote Accessibility Control", @"com.apple.accessibility.axremoted"],
        @[@"gn-motiontrackingd", @"Accessibility Motion Tracking", @"com.apple.accessibility.motiontrackingd"],
        @[@"gn-biomed", @"Activity-Based Suggestions Data", @"com.apple.biomed"],
        @[@"gn-ckdiscretionaryd", @"Background iCloud Task Scheduling", @"com.apple.ckdiscretionaryd"],
        @[@"gn-dataaccessd", @"Account Data Sync", @"com.apple.dataaccess.dataaccessd"],
        @[@"gn-exchangesyncd", @"Exchange Account Sync", @"com.apple.exchangesyncd"],
        @[@"gn-eyedropperd", @"Screen Color Picker", @"com.apple.uikit.eyedropperd"],
        @[@"gn-homeenergyd", @"Home Energy Updates", @"com.apple.homeenergyd"],
        @[@"gn-homeeventsd", @"Home Event Helper", @"com.apple.homeeventsd"],
        @[@"gn-jetpackassetd", @"Jetpack Content Helper", @"com.apple.jetpackassetd"],
        @[@"gn-mstreamd", @"Photo Stream Helper", @"com.apple.mediastream.mstreamd"],
        @[@"gn-pointeruid", @"Mouse and Trackpad Pointer", @"com.apple.PointerUI.pointeruid"],
        @[@"gn-previewsd", @"App Design Previews", @"com.apple.dt.previewsd"],
        @[@"gn-replicatord", @"Data Copy Helper", @"com.apple.replicatord"],
        @[@"gn-contentlinkingd", @"Related Content Links", @"com.apple.synapse.contentlinkingd"],
        @[@"gn-cloudtelemetryd", @"iCloud Diagnostic Reports", @"com.apple.cloudtelemetryd"],
        @[@"gn-filederivatived", @"File Preview Copy Generation", @"com.apple.filederivatived"],
        @[@"gn-shazameventsd", @"Music Recognition History Updates", @"com.apple.shazameventsd"],
        @[@"gn-visualintelligenced", @"Visual Intelligence", @"com.apple.visualintelligenced"],
        @[@"gn-agentstored", @"AI Task Storage Helper", @"com.apple.GenerativeFunctions.agentstored"],
        @[@"gn-cksharingmanagementd", @"Shared iCloud App Data", @"com.apple.cksharingmanagementd"],
        @[@"gn-messagesescrowd", @"Messages Recovery Helper", @"com.apple.messagesescrowd"],
        @[@"gn-imageplaygroundd", @"Image Playground", @"com.apple.imageplaygroundd"],
        @[@"gn-callverificationd", @"Call Verification Helper", @"com.apple.callverificationd"],
        @[@"gn-cameraispd", @"Camera Image Processing", @"com.apple.cameraispd"],
        @[@"gn-clocksyncd", @"Device Clock Sync Helper", @"com.apple.clocksyncd"],
        @[@"gn-dbtelemetryd", @"Database Error Reports", @"com.apple.libsqlite3.dbtelemetryd"],
        @[@"gn-diagnosticscheckupd", @"Diagnostic Checkups", @"com.apple.diagnosticscheckupd"],
        @[@"gn-fpassetmanagerd", @"Cloud File Download Helper", @"com.apple.fpassetmanagerd"],
        @[@"gn-hybridsearchd", @"Combined Search Helper", @"com.apple.hybridsearchd"],
        @[@"gn-riskdatad", @"Risk Assessment Helper", @"com.apple.riskdatad"],
        @[@"gn-sharereportingd", @"Sharing Report Helper", @"com.apple.sharereportingd"],
        @[@"gn-symptomsd-darwin", @"System Health Reports", @"com.apple.symptomsd-darwin"],
        @[@"gn-inputanalyticsd", @"Input Usage Reports", @"com.apple.inputanalyticsd"],
        @[@"gn-metrickitd", @"App Performance Reports", @"com.apple.metrickitd"],
        @[@"gn-photosfaced", @"Photos Face Helper", @"com.apple.photosface"],
        @[@"gn-sportsd", @"Sports Updates", @"com.apple.sportsd"],
        @[@"gn-wifivelocityd", @"Wi-Fi Troubleshooting Helper", @"com.apple.wifivelocityd"],
        @[@"gn-textunderstandingd", @"Text Understanding", @"com.apple.textunderstandingd"],
        @[@"gn-proactiveeventtrackerd", @"Activity-Based Event Suggestions", @"com.apple.proactiveeventtrackerd"],
        @[@"gn-locationpushd", @"Remote Location Update Helper", @"com.apple.locationpushd"],
        @[@"gn-modelmanagerd", @"AI Model Loading", @"com.apple.modelmanagerd"],
        @[@"gn-gamesaved", @"Game Save Helper", @"com.apple.gamesaved"],
        @[@"gn-syncdefaultsd", @"Settings Sync", @"com.apple.syncdefaultsd"],
        @[@"gn-securityuploadd", @"Security Report Uploads", @"com.apple.securityuploadd"],
        @[@"gn-watchlistd", @"TV Watchlist Updates", @"com.apple.watchlistd"],
        @[@"gn-swiftuitraced", @"App Interface Tracing", @"com.apple.swiftuitracingsupport.xpc"],
        @[@"gn-soundanalysisd", @"Sound Recognition Service", @"com.apple.soundanalysisd"],
        @[@"gn-powerdatad", @"Power Use Reports", @"com.apple.powerdatad"],
        @[@"gn-facemetricsd", @"Face Metrics Helper", @"com.apple.facemetricsd"],
        @[@"gn-contactsdonationagent", @"Contact Suggestions Data", @"com.apple.contacts.donation-agent"],
        @[@"gn-voicebankingd", @"Personal Voice Processing", @"com.apple.voicebankingd"],
        @[@"gn-voicememod", @"Voice Memos Background Tasks", @"com.apple.voicememod"],
        @[@"gn-amsondevicestoraged", @"Apple Media Storage Helper", @"com.apple.amsondevicestoraged"],
        @[@"gn-intelligencetasksd", @"Background Intelligence Tasks", @"com.apple.intelligencetasksd"],
        @[@"gn-accessoryupdaterd", @"Accessory Software Updates", @"com.apple.accessoryupdaterd"],
        @[@"gn-deferredmediad", @"Photo and Video Finishing", @"com.apple.deferredmediad"],
        @[@"gn-mediaplaybackd", @"Media Playback Helper", @"com.apple.mediaplaybackd"],
        @[@"gn-mediasetupd", @"Media Setup Helper", @"com.apple.mediasetupd"],
        @[@"gn-enhancedloggingd", @"Extra System Logs", @"com.apple.enhancedloggingd"],
        @[@"gn-betaenrollmentd", @"Beta Update Enrollment", @"com.apple.betaenrollmentd"],
        @[@"gn-remoteappintentsd", @"App Actions Across Devices", @"com.apple.remoteappintentsd"],
        @[@"gn-safetyalertsd", @"Safety Alert Helper", @"com.apple.safetyalertsd"],
        @[@"gn-relatived", @"Relative Service", @"com.apple.relatived"],
        @[@"gn-naturallanguaged", @"System Text Analysis", @"com.apple.naturallanguaged"],
        @[@"gn-textcontextd", @"Context-Aware Text Help", @"com.apple.textcontextd"],
        @[@"gn-ospredictiond", @"Battery Predictions", @"com.apple.ospredictiond"],
        @[@"gn-locationaccessstored", @"Location Access History", @"com.apple.locationaccessstored"],
        @[@"gn-powerexperienced", @"Power Mode Management", @"com.apple.powerexperienced"],
        @[@"gn-powerexceptionsd", @"Power Limit Exception Helper", @"com.apple.powerexceptionsd"],
        @[@"gn-proximitycontrold", @"Nearby Device Controls", @"com.apple.proximitycontrold"],
        @[@"gn-webkit-adattributiond", @"WebKit Ad Attribution", @"com.apple.webkit.adattributiond"],
        @[@"gn-privacyaccountingd", @"Privacy Accounting Service", @"com.apple.privacyaccountingd"],
        @[@"gn-parsec-fbf", @"Parsec Feedback Telemetry", @"com.apple.parsec-fbf"],
        @[@"gn-sensorkitd", @"SensorKit Research Service", @"com.apple.sensorkitd"],
        @[@"gn-activitysharingd", @"Activity Sharing Sync", @"com.apple.activitysharingd"],
        @[@"gn-activityawardsd", @"Fitness Awards Service", @"com.apple.activityawardsd"],
        @[@"gn-maps-geocorrectiond", @"Maps Geo Correction", @"com.apple.Maps.geocorrectiond"],
        @[@"gn-maps-pushdaemon", @"Maps Push Daemon", @"com.apple.Maps.mapspushd"],
        @[@"gn-safarifetcherd", @"Safari Background Fetcher", @"com.apple.safarifetcherd"],
        @[@"gn-safari-historyd", @"Safari History Indexing", @"com.apple.Safari.History"],
        @[@"gn-safari-safebrowsing", @"Safari Safe Browsing Service", @"com.apple.Safari.SafeBrowsing.Service"],
        @[@"gn-webkit-webpushd", @"Web Push Notifications", @"com.apple.webkit.webpushd"],
        @[@"gn-textcomposerd", @"Text Composer Service", @"com.apple.textcomposerd"],
        @[@"gn-speechmodeltrainingd", @"Speech Model Training", @"com.apple.speechmodeltrainingd"],
        @[@"gn-reversetemplated", @"Suggestions Template Extraction", @"com.apple.reversetemplated"],
        @[@"gn-featureaccessd", @"Feature Entitlements Service", @"com.apple.featureaccessd"],
        @[@"gn-cloudsettingssyncagent", @"Cloud Settings Sync", @"com.apple.cloudsettingssyncagent"],
        @[@"gn-recentsd", @"Recent Contacts History", @"com.apple.recentsd"],
        @[@"gn-keychainsharingmessagingd", @"Keychain Group Sharing Sync", @"com.apple.keychainsharingmessagingd"],
        @[@"gn-assetcachelocatorservice", @"Content Caching Discovery", @"com.apple.AssetCacheLocatorService"],
        @[@"gn-watchconnectivityd", @"Watch Connectivity Daemon", @"com.apple.wcd"],
        @[@"gn-announced", @"Announce Notifications", @"com.apple.announced"],
        @[@"gn-barcodesupport-notification", @"Barcode Notification Service", @"com.apple.BarcodeSupport.BarcodeNotificationService"],
        @[@"gn-photos-imageconversionservice", @"Photo Conversion Service", @"com.apple.photos.ImageConversionService"],
        @[@"gn-photos-videoconversionservice", @"Video Conversion Service", @"com.apple.photos.VideoConversionService"],
        @[@"gn-quicklook-thumbnailsagent", @"Thumbnail Generation Service", @"com.apple.quicklook.ThumbnailsAgent"],
        @[@"gn-healtheventsd", @"Health Events Daemon", @"com.apple.healtheventsd"],
        @[@"gn-webinspectord", @"Remote Web Inspector", @"com.apple.webinspectord"],
        @[@"gn-abdatabasedoctor", @"Address Book Doctor", @"com.apple.ABDatabaseDoctor"],
        @[@"gn-progressd", @"ClassKit Progress Daemon", @"com.apple.progressd"],
        @[@"gn-storagedatad", @"Storage Breakdown Service", @"com.apple.storagedatad"],
        @[@"gn-tzlinkd", @"Time Zone Database Linker", @"com.apple.tzlinkd"],
        @[@"gn-businessservicesd", @"Apple Business Chat Service", @"com.apple.businessservicesd"],
        @[@"gn-carkitd", @"CarPlay Daemon", @"com.apple.carkitd"],
        @[@"gn-useractivityd", @"Handoff & Universal Clipboard", @"com.apple.coreservices.useractivityd"],
        @[@"gn-maps-destinationd", @"Maps Suggested Destinations", @"com.apple.maps.destinationd"],
        @[@"gn-nanobackupd", @"Apple Watch Backup Service", @"com.apple.nanobackupd"],
        @[@"gn-passcodenagd", @"Passcode Policy Nag Daemon", @"com.apple.managedconfiguration.passcodenagd"],
        @[@"gn-safetycheckd", @"Safety Check Daemon", @"com.apple.safetycheckd"],
        @[@"gn-hearingaid-heard", @"Hearing Devices Daemon", @"com.apple.accessibility.heard"],
        @[@"gn-cmfsyncagent", @"Blocked Contacts Sync", @"com.apple.cmfsyncagent"],
        @[@"gn-agxgpu-raw-counter", @"AGX GPU Counters", @"com.apple.AGXGPURawCounter"],
        @[@"gn-ak-diagnostic-extension", @"AuthKit Diagnostics", @"com.apple.AKDiagnosticExtension"],
        @[@"gn-biomeagent", @"Biome Agent", @"com.apple.BiomeAgent"],
        @[@"gn-classkit-diagnostic-extension", @"ClassKit Diagnostics", @"com.apple.ClassKitDiagnosticExtension"],
        @[@"gn-core-location-agent", @"Location Helper Agent", @"com.apple.CoreLocationAgent"],
        @[@"gn-crash-housekeeping", @"Crash Cleanup", @"com.apple.CrashHousekeeping"],
        @[@"gn-duet-expert-center", @"Activity Prediction Center", @"com.apple.DuetExpertCenter"],
        @[@"gn-dumppanic-accessory", @"Accessory Panic Dumps", @"com.apple.DumpPanic.Accessory"],
        @[@"gn-dumppanic-recoveryos", @"RecoveryOS Panic Dumps", @"com.apple.DumpPanic.RecoveryOS"],
        @[@"gn-gpu-raw-counter", @"GPU Raw Counters", @"com.apple.GPURawCounter"],
        @[@"gn-maps-map-push-agent", @"Maps Push Agent", @"com.apple.Maps.MapsMapPushAgent"],
        @[@"gn-problem-reporter", @"Problem Reporter", @"com.apple.ProblemReporter"],
        @[@"gn-reportcrash-root", @"Root Crash Reporter", @"com.apple.ReportCrash.Root"],
        @[@"gn-reportcrash-self", @"Self Crash Reporter", @"com.apple.ReportCrash.Self"],
        @[@"gn-spotlight-diagnostic", @"Spotlight Diagnostics", @"com.apple.SpotlightDiagnostic"],
        @[@"gn-submit-diag-info", @"Diagnostic Submission", @"com.apple.SubmitDiagInfo"],
        @[@"gn-tv-provider-signin-helper", @"TV Provider Sign-In Helper", @"com.apple.TVProviderSignInHelper"],
        @[@"gn-taptoradar", @"Tap to Radar", @"com.apple.TapToRadar"],
        @[@"gn-trace-harvest", @"Trace Harvesting", @"com.apple.TraceHarvest"],
        @[@"gn-adtrackingd", @"Ad Tracking", @"com.apple.adtrackingd"],
        @[@"gn-aggregated", @"Aggregated Data", @"com.apple.aggregated"],
        @[@"gn-aggregated-addaily", @"Daily Aggregated Data", @"com.apple.aggregated.addaily"],
        @[@"gn-analyticsagent", @"Analytics Agent", @"com.apple.analyticsagent"],
        @[@"gn-analyticsd-report", @"Analytics Report Upload", @"com.apple.analyticsd.report"],
        @[@"gn-analyticsd-upload", @"Analytics Upload", @"com.apple.analyticsd.upload"],
        @[@"gn-and-daemon", @"Background Activity Daemon", @"com.apple.and"],
        @[@"gn-ap-adprivacyd", @"Ad Privacy Daemon", @"com.apple.ap.adprivacyd"],
        @[@"gn-ap-adservicesd", @"Ad Services Daemon", @"com.apple.ap.adservicesd"],
        @[@"gn-ap-promotedcontentd", @"Promoted Content Daemon", @"com.apple.ap.promotedcontentd"],
        @[@"gn-applessdstatistics", @"App Store Statistics", @"com.apple.applessdstatistics"],
        @[@"gn-appstored", @"App Store Daemon", @"com.apple.appstored"],
        @[@"gn-asp-carry-log", @"ASP Carry Log", @"com.apple.aspCarryLog"],
        @[@"gn-awdd", @"Wireless Analytics Daemon", @"com.apple.awdd"],
        @[@"gn-bosreporter", @"BOS Reporter", @"com.apple.bosreporter"],
        @[@"gn-boswatcher", @"BOS Watcher", @"com.apple.boswatcher"],
        @[@"gn-contactsdonationagent-direct", @"Contacts Donation Agent", @"com.apple.contactsdonationagent"],
        @[@"gn-contentlinkingd-direct", @"Content Linking Daemon", @"com.apple.contentlinkingd"],
        @[@"gn-cplogd", @"Carrier Log Daemon", @"com.apple.cplogd"],
        @[@"gn-cr4shedd", @"Crash Reporter Helper", @"com.apple.cr4shedd"],
        @[@"gn-crashd", @"Crash Daemon", @"com.apple.crashd"],
        @[@"gn-daily", @"Daily Data Collection", @"com.apple.daily"],
        @[@"gn-devicecheckd", @"DeviceCheck Daemon", @"com.apple.devicecheckd"],
        @[@"gn-dprivacyd", @"Data Privacy Daemon", @"com.apple.dprivacyd"],
        @[@"gn-dt-fetchsymbolsd", @"Symbol Fetch Daemon", @"com.apple.dt.fetchsymbolsd"],
        @[@"gn-hangdetectiond", @"Hang Detection", @"com.apple.hangdetectiond"],
        @[@"gn-helpd", @"Help Daemon", @"com.apple.helpd"],
        @[@"gn-homed", @"Home Daemon", @"com.apple.homed"],
        @[@"gn-homehubd", @"Home Hub Daemon", @"com.apple.homehubd"],
        @[@"gn-ios-diagnostics-d", @"iOS Diagnostics", @"com.apple.iosdiagnosticsd"],
        @[@"gn-locationmenu", @"Location Menu Helper", @"com.apple.locationmenu"],
        @[@"gn-maps-destinationd-legacy", @"Maps Destination Daemon", @"com.apple.maps_destinationd"],
        @[@"gn-marco-agent", @"Marco Agent", @"com.apple.marcoagent"],
        @[@"gn-milod", @"Milod Helper", @"com.apple.milod"],
        @[@"gn-mobile-obliteration", @"Erase Daemon", @"com.apple.mobile.obliteration"],
        @[@"gn-mobile-storage-mounter", @"Storage Mounter", @"com.apple.mobile.storage_mounter"],
        @[@"gn-mobile-storage-mounter-proxy", @"Storage Mounter Proxy", @"com.apple.mobile.storage_mounter_proxy"],
        @[@"gn-nand-aspcarry", @"NAND Carry Log", @"com.apple.nand.aspcarry"],
        @[@"gn-navd", @"Navigation Daemon", @"com.apple.navd"],
        @[@"gn-nearby-d", @"Nearby Daemon", @"com.apple.nearbyd"],
        @[@"gn-newsyslog", @"System Log Rotation", @"com.apple.newsyslog"],
        @[@"gn-osanalytics-agent", @"OS Analytics Agent", @"com.apple.osanalytics.OsAnalyticsAgent"],
        @[@"gn-osanalytics-osanalyticshelper", @"OS Analytics Helper", @"com.apple.osanalytics.osanalyticshelper"],
        @[@"gn-osanalytics-osanalyticshelper-agent", @"OS Analytics Helper Agent", @"com.apple.osanalytics.osanalyticshelper.agent"],
        @[@"gn-osanalyticshelper", @"Analytics Helper", @"com.apple.osanalyticshelper"],
        @[@"gn-perfdiags-selfenabled", @"Performance Diagnostics", @"com.apple.perfdiagsselfenabled"],
        @[@"gn-pfd", @"Power Failure Diagnostics", @"com.apple.pfd"],
        @[@"gn-photosfaced-direct", @"Photos Face Daemon", @"com.apple.photosfaced"],
        @[@"gn-powerlog", @"Power Log", @"com.apple.powerlog"],
        @[@"gn-powerlog-helper-d", @"Power Log Helper", @"com.apple.powerlogHelperd"],
        @[@"gn-powerlogd", @"Power Log Daemon", @"com.apple.powerlogd"],
        @[@"gn-problem-reporter-d", @"Problem Reporter Daemon", @"com.apple.problemreporterd"],
        @[@"gn-rapportd", @"Rapport Daemon", @"com.apple.rapportd"],
        @[@"gn-reportd", @"Reporting Daemon", @"com.apple.reportd"],
        @[@"gn-routine-d", @"Routine Daemon", @"com.apple.routined"],
        @[@"gn-screentimed", @"Screen Time Daemon", @"com.apple.screentimed"],
        @[@"gn-sharingd", @"Sharing Daemon", @"com.apple.sharingd"],
        @[@"gn-sharktrace", @"Shark Trace", @"com.apple.sharktrace"],
        @[@"gn-siri-actions-d", @"Siri Actions", @"com.apple.siriactionsd"],
        @[@"gn-spindump-agent", @"Spin Dump Agent", @"com.apple.spindump_agent"],
        @[@"gn-symptomsd-diag-agent", @"Symptoms Diagnostic Agent", @"com.apple.symptomsd-diag.agent"],
        @[@"gn-symptomsd-distributed", @"Symptoms Distributed", @"com.apple.symptomsd.distributed"],
        @[@"gn-symptomsd-distributed-agent", @"Symptoms Distributed Agent", @"com.apple.symptomsd.distributed-agent"],
        @[@"gn-symptomsd-helper", @"Symptoms Helper", @"com.apple.symptomsd.helper"],
        @[@"gn-sysdiagnose-agent", @"Sysdiagnose Agent", @"com.apple.sysdiagnose_agent"],
        @[@"gn-tailspin", @"Tailspin Tracer", @"com.apple.tailspin"],
        @[@"gn-terminusd", @"Terminus Daemon", @"com.apple.terminusd"],
        @[@"gn-triald-system", @"System Trial Daemon", @"com.apple.triald.system"],
        @[@"gn-usbc-telemetry-d", @"USB-C Telemetry", @"com.apple.usbctelemetryd"],
        @[@"gn-userreportd", @"User Report Daemon", @"com.apple.userreportd"],
        @[@"gn-uwbd", @"Ultra Wideband Daemon", @"com.apple.uwbd"],
        @[@"gn-vibrationmanagerd", @"Vibration Manager", @"com.apple.vibrationmanagerd"],
        @[@"gn-webprivacyd", @"Web Privacy Daemon", @"com.apple.webprivacyd"],
        @[@"gn-wifi-p2p-d", @"Wi-Fi Peer-to-Peer Daemon", @"com.apple.wifip2pd"],
        @[@"gn-wifi-report-d", @"Wi-Fi Report Daemon", @"com.apple.wifireportd"],
        @[@"gn-appleads", @"Apple Ad Services", @"com.apple.promotedcontentd,com.apple.adprivacyd,com.apple.adservicesd"],
        @[@"gn-feedback", @"Feedback Background Tasks", @"com.apple.feedbackd"],
        @[@"gn-settingsstats", @"Settings Usage Reports", @"com.apple.settings-statsd"],
        @[@"gn-analyticshelper", @"System Usage Reports", @"com.apple.analyticsd.admin,com.apple.analyticsd.events"],
        @[@"gn-audioanalytics", @"Audio Problem Reports", @"com.apple.audioanalyticsd"],
        @[@"gn-ecosystemanalytics", @"Cross-Device Usage Reports", @"com.apple.ecosystemanalyticsd"],
        @[@"gn-metrics", @"System Measurement Reports", @"com.apple.metricsd"],
        ];
        NSMutableArray<CYDaemonGroup *> *out = [NSMutableArray arrayWithCapacity:rows.count];
        for (NSArray<NSString *> *row in rows) {
            NSArray<NSString *> *labels = [row[2] componentsSeparatedByString:@","];
            [out addObject:advanced(row[0], row[1], @"gearshape.2",
                [NSString stringWithFormat:@"Stops %@. Switch back on to remove the disabled entry and restore it after restart.",
                    [labels componentsJoinedByString:@", "]],
                @"Other parts of iOS may rely on this service. If something stops working, switch it back on and restart.",
                labels)];
        }
        groups = [out copy];
    });
    return groups;
}

NSArray<CYDaemonGroup *> *daemon_catalog_groups(void)
{
    static NSArray<CYDaemonGroup *> *groups;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        groups = @[
            group(@"ota", @"Software Updates", @"arrow.down.circle",
                  @"iOS stops checking for and downloading updates. Same switch as OTA Updates.", nil,
                  @[ @"com.apple.mobile.softwareupdated", @"com.apple.OTATaskingAgent",
                     @"com.apple.softwareupdateservicesd", @"com.apple.mobile.NRDUpdated" ]),
            group(@"usage", @"Usage Tracking", @"chart.bar",
                  @"Stops collecting app usage statistics.", nil,
                  @[ @"com.apple.UsageTrackingAgent" ]),
            group(@"screentime", @"Screen Time", @"hourglass",
                  @"Screen Time limits, Ask to Buy and Family Sharing requests stop working.", nil,
                  @[ @"com.apple.ScreenTimeAgent", @"com.apple.familycircled",
                     @"com.apple.familynotification", @"com.apple.asktod" ]),
            group(@"gamecenter", @"Game Center", @"gamecontroller",
                  @"Game Center sign-in, achievements and leaderboards stop working.", nil,
                  @[ @"com.apple.gamed" ]),
            group(@"tips", @"Tips", @"lightbulb",
                  @"No more Tips notifications.", nil,
                  @[ @"com.apple.tipsd" ]),
            group(@"followup", @"Setup Suggestions", @"exclamationmark.bubble",
                  @"Removes Settings suggestions such as “Finish setting up your iPhone”.", nil,
                  @[ @"com.apple.followupd" ]),
            group(@"wapi", @"Chinese WLAN (WAPI)", @"wifi",
                  @"WAPI networks, used mainly in China, can no longer be joined.", nil,
                  @[ @"com.apple.wifi.wapic" ]),
            group(@"vpn", @"IPsec VPN", @"lock.shield",
                  @"The built-in IPsec (IKEv1) VPN stops working. VPN apps are not affected.", nil,
                  @[ @"com.apple.racoon" ]),
            group(@"assistivetouch", @"AssistiveTouch", @"circle.circle",
                  @"The AssistiveTouch button stops working.", nil,
                  @[ @"com.apple.assistivetouchd" ]),
            group(@"hotspot", @"Personal Hotspot", @"personalhotspot",
                  @"Sharing your cellular connection stops working.", nil,
                  @[ @"com.apple.MobileInternetSharing" ]),
            group(@"watchface", @"Watch Face Sync", @"applewatch",
                  @"Apple Watch faces no longer sync from this iPhone.", nil,
                  @[ @"com.apple.nanotimekitcompaniond" ]),
            group(@"musiccloud", @"Music Cloud Library", @"music.note",
                  @"Apple Music / iTunes cloud library sync stops.", nil,
                  @[ @"com.apple.itunescloudd" ]),
            advanced(@"diagnostics", @"Diagnostics", @"stethoscope",
                  @"Hardware and performance diagnostics stop, including sysdiagnose.", nil,
                  @[ @"com.apple.diagnosticd", @"com.apple.diagnosticextensionsd",
                     @"com.apple.diagnosticservicesd", @"com.apple.diagnosticspushd",
                     @"com.apple.symptomsd-diag", @"com.apple.sysdiagnose",
                     @"com.apple.sysdiagnose_helper" ]),
            advanced(@"crashreports", @"Logs & Crash Reports", @"doc.text.magnifyingglass",
                  @"System logging and crash reports stop.",
                  @"Panic and crash logs are no longer saved, so a reboot from a failed run can't be diagnosed. Turn this back on before reporting a bug.",
                  @[ @"com.apple.ReportCrash", @"com.apple.ReportMemoryException", @"com.apple.OTACrashCopier",
                     @"com.apple.analyticsd", @"com.apple.wifianalyticsd", @"com.apple.aslmanager",
                     @"com.apple.coresymbolicationd", @"com.apple.crash_mover",
                     @"com.apple.crashreportcopymobile", @"com.apple.DumpBasebandCrash",
                     @"com.apple.DumpPanic", @"com.apple.logd", @"com.apple.logd_helper",
                     @"com.apple.logd_reporter", @"com.apple.hangreporter", @"com.apple.hangtracerd",
                     @"com.apple.spindump", @"com.apple.tailspind", @"com.apple.rtcreportingd",
                     @"com.apple.signpost.signpost_reporter",
                     @"com.apple.pluginkit.pkreporter", @"com.apple.ProxiedCrashCopier.ProxyingDevice", @"com.apple.ReportSystemMemory" ]),
            advanced(@"spotlight", @"Spotlight", @"magnifyingglass",
                  @"Searching from the Home Screen and in apps stops working.",
                  @"Spotlight search, app search and Siri Suggestions stop working.",
                  @[ @"com.apple.searchd", @"com.apple.corespotlightservice",
                     @"com.apple.spotlightknowledged", @"com.apple.spotlightknowledged.updater",
                     @"com.apple.spotlight.IndexAgent" ]),
            advanced(@"siri", @"Siri & Dictation", @"waveform",
                  @"Siri, Voice Control and dictation stop working.",
                  @"Siri, “Hey Siri”, Voice Control and keyboard dictation stop working.",
                  @[ @"com.apple.assistant_service", @"com.apple.assistantd", @"com.apple.voiced" ]),
            advanced(@"health", @"HealthKit", @"heart",
                  @"The Health app and apps that use health data stop getting updates.",
                  @"Health data stops being recorded and synced, including from Apple Watch.",
                  @[ @"com.apple.healthd" ]),
            advanced(@"wallet", @"Wallet", @"wallet.pass",
                  @"Wallet passes and Apple Pay stop working.",
                  @"Apple Pay, transit cards, car keys and all Wallet passes stop working.",
                  @[ @"com.apple.passd" ]),
            advanced(@"location", @"Location Services", @"location",
                  @"GPS and everything that needs your location stops working.",
                  @"Maps, Find My, Weather, location-based reminders and Cyanide's Location Services toggle stop working.",
                  @[ @"com.apple.locationd" ]),
            advanced(@"thermal", @"Thermal Monitor", @"thermometer.medium",
                  @"iOS stops lowering performance when the device gets warm.",
                  @"Without thermalmonitord iOS no longer throttles when hot. The device can get very warm under load; the hardware still shuts down at critical temperatures.",
                  @[ @"com.apple.thermalmonitord" ]),
        ];
        groups = [groups arrayByAddingObjectsFromArray:daemon_catalog_extended_groups()];
    });
    return groups;
}

// These labels were in Cyanide's older catalog, but were removed after the
// iOS 17/18 launchd job audit. syslogd followed after the iOS 27 audit: Apple
// ships its job disabled there, so the switch did nothing. Keep this list explicit and finite: persisted
// entries for these labels can be recovered, while arbitrary plist keys never
// become an in-app write route.
static NSArray<NSString *> *daemon_catalog_legacy_labels(void)
{
    static NSArray<NSString *> *labels;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        labels = @[
            @"com.apple.atc.atwakeup",
            @"com.apple.wapic",
            @"com.apple.printd",
            @"com.apple.sysdiagnose.darwinos",
            @"com.apple.ReportCrash.Jetsam",
            @"com.apple.logd.admin",
            @"com.apple.logd.events",
            @"com.apple.logd.watchdog",
            @"com.apple.logd_reporter.report_statistics",
            @"com.apple.system.logger",
            @"com.apple.ProxiedCrashCopier",
            @"com.apple.syslogd",
        ];
    });
    return labels;
}

BOOL daemon_catalog_contains_label(NSString *label)
{
    static NSSet<NSString *> *all;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableSet *s = [NSMutableSet set];
        for (CYDaemonGroup *g in daemon_catalog_groups()) [s addObjectsFromArray:g.labels];
        all = s;
    });
    return [label isKindOfClass:NSString.class] && [all containsObject:label];
}

BOOL daemon_catalog_is_legacy_label(NSString *label)
{
    static NSSet<NSString *> *legacy;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ legacy = [NSSet setWithArray:daemon_catalog_legacy_labels()]; });
    return [label isKindOfClass:NSString.class] && [legacy containsObject:label];
}

BOOL daemon_catalog_change_is_allowed(NSString *label, BOOL disable)
{
    // A force-enabled job cannot be disabled through disabled.plist. Never
    // write an entry that launchd will ignore. Enabling stays allowed so an
    // entry saved by an older version can be cleaned up.
    if (disable && daemon_catalog_label_is_force_enabled(label)) return NO;
    if (daemon_catalog_contains_label(label)) return YES;
    // Legacy rows are recovery-only. In particular, do not let an arbitrary
    // persisted key or a fabricated UI request become a new disabled entry.
    return !disable && daemon_catalog_is_legacy_label(label);
}

CYDaemonGroup *daemon_catalog_legacy_recovery_group(NSDictionary *disabled)
{
    if (![disabled isKindOfClass:NSDictionary.class]) return nil;
    NSMutableArray<NSString *> *present = [NSMutableArray array];
    for (NSString *label in daemon_catalog_legacy_labels()) {
        id value = disabled[label];
        if ([value isKindOfClass:NSNumber.class] && [value boolValue]) [present addObject:label];
    }
    if (!present.count) return nil;
    return advanced(@"legacy-recovery", @"Legacy Disabled Services", @"arrow.uturn.backward.circle",
                    @"Older Cyanide versions could disable these labels. Their job presence is not checked on this OS; switch them on to remove the persisted entry.",
                    nil, present);
}

NSString *daemon_catalog_executable_guess(NSString *label)
{
    static NSDictionary<NSString *, NSString *> *known;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        known = @{
            @"com.apple.ProxiedCrashCopier.ProxyingDevice": @"ProxiedCrashCopier",
            @"com.apple.spotlightknowledged.updater": @"spotlightknowledged",
        };
    });
    return known[label] ?: [label componentsSeparatedByString:@"."].lastObject;
}
