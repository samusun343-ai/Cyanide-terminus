//
//  camera_hidden.m
//  Cyanide
//
//  See camera_hidden.h. Same careful preference-file path as
//  preference_switches.m: flush cfprefsd caches, save originals in
//  Cyanide's own defaults before the first change, write through
//  cy_preference_file_change, then read back after a settle.
//

#import "camera_hidden.h"
#import "update_blocker.h"
#import "../kexploit/terminus_sbx.h"
#import "../utils/file_access.h"
#include <dlfcn.h>
#include <unistd.h>

extern void log_user(const char *fmt, ...);

static NSString * const kCAMFolder = @"/private/var/mobile/Library/Preferences";
static NSString * const kCAMFile = @"com.apple.camera.plist";
static NSString * const kCAMOriginals = @"CameraHiddenOriginals";

// Every key below is a real string in 24A446 CameraUI. Bool-shaped
// Allow*/Enable* keys only; value-typed keys (resolutions, timers,
// styles) are deliberately not guessed at.
static const CAMHiddenKey kKeys[] = {
    { "Histogram", "CAMUserPreferenceEnableHistogram",
      "Histogram overlay. Capability: histogramSupported." },
    { "Histogram (feature development)", "CAMFeatureDevelopmentEnableHistogram",
      "Feature-development twin of the histogram switch." },
    { "ISO Control", "CAMFeatureDevelopmentAllowISOControl",
      "Manual ISO control." },
    { "Manual Focus Control", "CAMFeatureDevelopmentAllowManualFocusControl",
      "Manual focus control." },
    { "White Balance Control", "CAMFeatureDevelopmentAllowWhiteBalanceControl",
      "Manual white balance control." },
    { "Custom Exposure Control", "CAMFeatureDevelopmentAllowCustomExposureControl",
      "Custom exposure duration control." },
    { "Focal Length Picker", "CAMFeatureDevelopmentAllowFocalLengthPicker",
      "Focal length picker instead of zoom steps." },
    { "24MP Photos", "CAMFeatureDevelopmentAllow24MP",
      "Allow 24MP capture. Capability-gated by sensor." },
    { "All ProRes Configurations", "CAMFeatureDevelopmentAllowAllProResConfigurations",
      "All ProRes configurations. Capability: proResVideoSupported." },
    { "ProRes Control", "CAMUserPreferenceEnableProResControl",
      "ProRes format control. Capability: proResVideoSupported." },
    { "Photo Format Control", "CAMUserPreferenceEnablePhotoFormatControl",
      "Photo format control (HEIF/JPEG/RAW picker)." },
    { "Video Configuration Control", "CAMUserPreferenceEnableVideoConfigurationControl",
      "Video resolution/frame-rate control." },
    { "Linear DNG Control", "CAMUserPreferenceEnableLinearDNGControl",
      "Linear DNG (ProRAW) control. Capability-gated." },
    { "Front + Rear Simultaneous Video", "CAMUserPreferenceEnableFrontRearSimultaneousVideo",
      "Dual-camera video. Capability: frontRearSimultaneousVideoSupported." },
    { "Front + Rear Video (feature development)", "CAMFeatureDevelopmentFrontRearSimultaneousVideo",
      "Feature-development twin of dual-camera video." },
    { "Front Panorama", "CAMFeatureDevelopmentAllowFrontPanoramaCaptures",
      "Panorama with the front camera." },
    { "Intelligence Mode", "CAMFeatureDevelopmentIntelligenceMode",
      "Visual Intelligence camera mode. Capability: intelligenceModeSupported + eligibility." },
    { "Intelligence Mode (user preference)", "CAMUserPreferenceIntelligenceModeEnabled",
      "User-preference twin of Intelligence mode." },
    { "Provenance Capture", "CAMFeatureDevelopmentEnableProvenance",
      "Photo provenance metadata. Capability: provenance supported per lens." },
    { "Interval Timer Capture", "CAMFeatureDevelopmentIntervalTimerCaptureEnabled",
      "Intervalometer capture." },
    { "True Video", "CAMFeatureDevelopmentAllowTrueVideo",
      "True Video mode. Capability: trueVideoSupported." },
    { "Smart Framing", "CAMFeatureDevelopmentAllowSmartFraming",
      "Smart framing auto zoom/rotation." },
    { "Classic Mode Switching", "CAMUserPreferenceClassicModeSwitchingEnabled",
      "Classic mode dial switching." },
    { "Lock Button as Shutter", "CAMUserPreferenceEnableLockAsShutter",
      "Side/lock button acts as shutter." },
    { "Responsive Shutter", "CAMUserPreferenceEnableResponsiveShutter",
      "Capture on touch-down. Capability: responsiveShutterSupported." },
    { "Show Image Analysis", "CAMUserPreferenceShowImageAnalysis",
      "Image analysis overlay (text/objects)." },
    { "Always Show Flash Indicator", "CAMUserPreferenceAlwaysShowFlashIndicator",
      "Keep the flash indicator visible." },
    { "Always Show Live Photo Indicator", "CAMUserPreferenceAlwaysShowLivePhotoIndicator",
      "Keep the Live Photo indicator visible." },
    { "Always Show Exposure Indicator", "CAMUserPreferenceAlwaysShowExposureDurationIndicator",
      "Keep the exposure duration indicator visible." },
    { "Always Show White Balance Indicator", "CAMUserPreferenceAlwaysShowWhiteBalanceIndicator",
      "Keep the white balance indicator visible." },
    { "Always Show Lens Position Indicator", "CAMUserPreferenceAlwaysShowLensPositionIndicator",
      "Keep the lens position indicator visible." },
    { "Debug Transient Assets", "CAMUserPreferenceDebugTransientAssets",
      "Debug: keep transient capture assets." },
    { "Semantic Development", "CAMUserPreferenceEnableSemanticDevelopment",
      "Semantic development filters. Capability: semanticDevelopmentSupported." },
    { NULL, NULL, NULL },
};

const CAMHiddenKey *cam_hidden_keys(void) { return kKeys; }

static NSString *cam_path(void)
{
    return [kCAMFolder stringByAppendingPathComponent:kCAMFile];
}

static BOOL cam_accessible(void)
{
    return access(kCAMFolder.fileSystemRepresentation, R_OK | W_OK | X_OK) == 0;
}

static void cam_get_access(void)
{
    if (cam_accessible()) return;
    (void)file_access_ensure(nil);
    (void)file_access_ensure_path(kCAMFolder);
    if (!cam_accessible()) (void)terminus_sbx_escape(nil);
}

static NSDictionary *cam_load(void)
{
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfFile:cam_path() options:0 error:&error];
    if (!data) {
        BOOL missing = [error.domain isEqualToString:NSCocoaErrorDomain] &&
                       error.code == NSFileReadNoSuchFileError;
        return missing && cam_accessible() ? @{} : nil;
    }
    id plist = [NSPropertyListSerialization propertyListWithData:data options:0
                                                          format:nil error:nil];
    return [plist isKindOfClass:NSDictionary.class] ? plist : nil;
}

static BOOL cam_is_on(id value)
{
    return [value respondsToSelector:@selector(boolValue)] && [value boolValue];
}

static void cam_flush(void)
{
    void (*flush)(CFStringRef, CFStringRef) =
        dlsym(RTLD_DEFAULT, "_CFPreferencesFlushCachesForIdentifier");
    if (flush) flush(CFSTR("com.apple.camera"), kCFPreferencesCurrentUser);
}

NSDictionary<NSString *, NSNumber *> *cam_hidden_read(void)
{
    cam_get_access();
    NSDictionary *plist = cam_load();
    if (!plist) {
        log_user("[CAMHIDDEN] com.apple.camera.plist can't be read.\n");
        return nil;
    }
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (const CAMHiddenKey *k = kKeys; k->title; k++) {
        NSString *key = @(k->key);
        result[key] = @(cam_is_on(plist[key]));
    }
    return result;
}

static BOOL cam_write(NSDictionary<NSString *, id> *edits)
{
    cam_flush();
    if (!cy_preference_file_change(cam_path(), edits)) return NO;
    cam_flush();
    usleep(1000000);   // still there once cfprefsd had time to write?
    return YES;
}

BOOL cam_hidden_set(NSString *key, BOOL on)
{
    cam_get_access();
    NSDictionary *plist = cam_load();
    if (!plist) {
        log_user("[CAMHIDDEN] %s: file can't be read, nothing changed.\n",
                 key.UTF8String);
        return NO;
    }
    if (cam_is_on(plist[key]) == on) {
        log_user("[CAMHIDDEN] %s already %s (readback).\n",
                 key.UTF8String, on ? "on" : "off");
        return YES;
    }
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *originals =
        [[d dictionaryForKey:kCAMOriginals] ?: @{} mutableCopy];
    id edit;
    if (on) {
        if (plist[key]) originals[key] = plist[key];
        edit = @YES;
    } else {
        edit = originals[key] ?: NSNull.null;
    }
    // Saved before the change: a crash in between must not lose them.
    [d setObject:originals forKey:kCAMOriginals];
    [d synchronize];
    BOOL ok = cam_write(@{ key: edit });
    NSDictionary *now = ok ? cam_load() : nil;
    ok = ok && now && cam_is_on(now[key]) == on;
    if (ok && !on) {
        [originals removeObjectForKey:key];
        [d setObject:originals.count ? originals : nil forKey:kCAMOriginals];
        [d synchronize];
    }
    log_user("[CAMHIDDEN] %s -> %s: %s. Readback proves the file write; "
             "whether Camera shows it depends on its capability gate.\n",
             key.UTF8String, on ? "on" : "off", ok ? "saved" : "not saved");
    return ok;
}

BOOL cam_hidden_restore_all(void)
{
    cam_get_access();
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSDictionary *originals = [d dictionaryForKey:kCAMOriginals] ?: @{};
    NSDictionary *plist = cam_load();
    if (!plist) {
        log_user("[CAMHIDDEN] restore: file can't be read, nothing changed.\n");
        return NO;
    }
    NSMutableDictionary *edits = [NSMutableDictionary dictionary];
    for (const CAMHiddenKey *k = kKeys; k->title; k++) {
        NSString *key = @(k->key);
        if (cam_is_on(plist[key]))
            edits[key] = originals[key] ?: NSNull.null;
    }
    if (!edits.count) {
        log_user("[CAMHIDDEN] restore: nothing to restore (readback).\n");
        return YES;
    }
    BOOL ok = cam_write(edits);
    NSDictionary *now = ok ? cam_load() : nil;
    if (ok && now) {
        for (NSString *key in edits)
            ok = ok && cam_is_on(now[key]) == cam_is_on(originals[key]);
    } else {
        ok = NO;
    }
    if (ok) {
        [d setObject:nil forKey:kCAMOriginals];
        [d synchronize];
    }
    log_user("[CAMHIDDEN] restore %lu keys: %s.\n",
             (unsigned long)edits.count, ok ? "saved" : "not saved");
    return ok;
}
