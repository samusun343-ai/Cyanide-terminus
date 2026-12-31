//
//  lockglyph.m
//  Cyanide
//
//  See lockglyph.h. How it works, with no code of ours in SpringBoard:
//
//  Reach (iOS 27.0.1 / 24A446, verified against the extracted SpringBoard,
//  CoverSheet and SpringBoardUIServices binaries):
//    SBLockScreenManager.coverSheetViewController
//      -> _proudLockViewController (CSProudLockViewController ivar)
//      -> proudLockContainerViewController (SBUIProudLockContainerViewController)
//      -> _proudLockIconView (SBUIProudLockIconView)
//  One overlay view per state is added inside the icon view, centered on it.
//  State changes are NSInvocation observers registered in SpringBoard:
//    scanning  SBLockScreenUndimmedNotification (wake to lock screen)
//    idle      SBLockScreenDimmedNotification / will-lock (also pauses video)
//    success   _UISystemApplicationDidUnlockNotification (+ variants)
//    failure   SBLockScreenPasscodeUIVisibilityUpdatedNotification
//  All four names are present in the 24A446 SpringBoard/UIKitCore binaries.
//  There is no distinct biometric-failure notification in 27.0.1, so the
//  failure media is keyed to the passcode UI appearing, which is what a
//  failed Face ID attempt leads to. Authentication itself is never touched:
//  nothing here delays, retries or blocks unlock.
//
//  Media: still image (UIImage), animated GIF/APNG (frames extracted with
//  ImageIO in SpringBoard, capped), or video (AVQueuePlayer + AVPlayerLooper
//  + AVPlayerLayer, like LiveWP). Built-in glyph: SF Symbol lock/checkmark/
//  xmark with a CoreAnimation pulse while scanning. Everything is retained
//  by a state dictionary associated with the icon view, so stop works from a
//  later session after detach. A respring discards all of it.
//

#import "lockglyph.h"
#import "remote_objc.h"
#import "sb_walk.h"
#import "../LogTextView.h"
#import "../TaskRop/RemoteCall.h"

#import <math.h>
#import <stdio.h>
#import <string.h>
#import <unistd.h>

#define LG_MAX_FRAMES 60

typedef enum {
    LGStateIdle = 0,
    LGStateScanning,
    LGStateSuccess,
    LGStateFailure,
    LGStateCount,
} LGState;

static const char *const kLGStateNames[LGStateCount] = {
    "idle", "scanning", "success", "failure",
};

// ---------------------------------------------------------------------------
// Small remote helpers (same shapes as fastlockx_lite / livewp)
// ---------------------------------------------------------------------------

static uint64_t lg_assoc_get(uint64_t owner, const char *keyName)
{
    uint64_t key = r_sel(keyName);
    if (!r_is_objc_ptr(owner) || !key) return 0;
    uint64_t value = r_dlsym_call(R_TIMEOUT, "objc_getAssociatedObject",
                                  owner, key, 0, 0, 0, 0, 0, 0);
    return r_is_objc_ptr(value) ? value : 0;
}

static void lg_assoc_set(uint64_t owner, const char *keyName, uint64_t value)
{
    uint64_t key = r_sel(keyName);
    if (!r_is_objc_ptr(owner) || !key) return;
    r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject",
                 owner, key, value, 1 /* RETAIN_NONATOMIC */, 0, 0, 0, 0);
}

static uint64_t lg_dict_get(uint64_t dict, const char *keyName)
{
    if (!r_is_objc_ptr(dict)) return 0;
    uint64_t key = r_nsstr_retained(keyName);
    if (!r_is_objc_ptr(key)) return 0;
    uint64_t value = r_msg2_main(dict, "objectForKey:", key, 0, 0, 0);
    r_msg2(key, "release", 0, 0, 0, 0);
    return r_is_objc_ptr(value) ? value : 0;
}

static void lg_dict_set(uint64_t dict, const char *keyName, uint64_t value)
{
    if (!r_is_objc_ptr(dict)) return;
    uint64_t key = r_nsstr_retained(keyName);
    if (!r_is_objc_ptr(key)) return;
    if (r_is_objc_ptr(value)) {
        r_msg2_main(dict, "setObject:forKey:", value, key, 0, 0);
    } else {
        r_msg2_main(dict, "removeObjectForKey:", key, 0, 0, 0);
    }
    r_msg2(key, "release", 0, 0, 0, 0);
}

static uint64_t lg_invocation(uint64_t target, const char *selName,
                              uint64_t arg, bool hasArg)
{
    if (!r_is_objc_ptr(target) || !selName || !r_responds(target, selName)) return 0;
    uint64_t sel = r_sel(selName);
    if (!sel) return 0;
    uint64_t signature = r_msg2_main(target, "methodSignatureForSelector:", sel, 0, 0, 0);
    if (!r_is_objc_ptr(signature)) return 0;
    uint64_t invCls = r_class("NSInvocation");
    uint64_t invocation = r_is_objc_ptr(invCls)
        ? r_msg2_main(invCls, "invocationWithMethodSignature:", signature, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(invocation)) return 0;
    uint64_t retained = r_msg2_main(invocation, "retain", 0, 0, 0, 0);
    if (r_is_objc_ptr(retained)) invocation = retained;
    r_msg2_main(invocation, "setTarget:", target, 0, 0, 0);
    r_msg2_main(invocation, "setSelector:", sel, 0, 0, 0);
    if (hasArg) {
        // setArgument:atIndex: copies from the pointer we pass; the argument
        // buffer must live in SpringBoard memory.
        uint64_t buf = r_alloc_str("12345678");
        if (!buf) {
            r_msg2_main(invocation, "release", 0, 0, 0, 0);
            return 0;
        }
        // Overwrite the scratch buffer with the argument value.
        remote_write(buf, &arg, sizeof(arg));
        r_msg2_main(invocation, "setArgument:atIndex:", buf, 2, 0, 0);
        r_free(buf);
    }
    r_msg2_main(invocation, "retainArguments", 0, 0, 0, 0);
    return invocation;
}

static bool lg_register_observer(uint64_t invocation, const char *name,
                                 uint64_t registry)
{
    if (!r_is_objc_ptr(invocation) || !name) return false;
    uint64_t centerCls = r_class("NSNotificationCenter");
    uint64_t center = r_is_objc_ptr(centerCls)
        ? r_msg2_main(centerCls, "defaultCenter", 0, 0, 0, 0) : 0;
    uint64_t invokeSel = r_sel("invoke");
    uint64_t nameStr = r_nsstr_retained(name);
    if (!r_is_objc_ptr(center) || !invokeSel || !r_is_objc_ptr(nameStr)) {
        if (r_is_objc_ptr(nameStr)) r_msg2(nameStr, "release", 0, 0, 0, 0);
        return false;
    }
    r_msg2_main(center, "addObserver:selector:name:object:",
                invocation, invokeSel, nameStr, 0);
    r_msg2(nameStr, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(registry)) {
        r_msg2_main(registry, "addObject:", invocation, 0, 0, 0);
    }
    return true;
}

// ---------------------------------------------------------------------------
// Reaching the proud lock icon view
// ---------------------------------------------------------------------------

static uint64_t lg_shared_instance(const char *className)
{
    uint64_t cls = r_class(className);
    if (!r_is_objc_ptr(cls)) return 0;
    uint64_t obj = r_msg(cls, r_sel("sharedInstance"), 0, 0, 0, 0);
    if (!r_is_objc_ptr(obj) && r_responds(cls, "sharedInstance")) {
        obj = r_msg2_main(cls, "sharedInstance", 0, 0, 0, 0);
    }
    return r_is_objc_ptr(obj) ? obj : 0;
}

static uint64_t lg_proud_lock_icon_view(void)
{
    uint64_t manager = lg_shared_instance("SBLockScreenManager");
    if (!manager) {
        printf("[LOCKGLYPH] diag: SBLockScreenManager missing\n");
        return 0;
    }
    uint64_t coverSheet = 0;
    if (r_responds(manager, "coverSheetViewController")) {
        coverSheet = r_msg2_main(manager, "coverSheetViewController", 0, 0, 0, 0);
    }
    if (!r_is_objc_ptr(coverSheet)) {
        printf("[LOCKGLYPH] diag: coverSheetViewController missing\n");
        return 0;
    }
    uint64_t proudLock = r_ivar_value(coverSheet, "_proudLockViewController");
    if (!r_is_objc_ptr(proudLock)) {
        printf("[LOCKGLYPH] diag: _proudLockViewController missing\n");
        return 0;
    }
    uint64_t container = 0;
    // 24A446: no proudLockContainerViewController getter; the container
    // is SBAmbientProudLockViewController's _proudLockContainerViewController
    // ivar (sb-objc dump). Selector kept as fallback for older builds.
    container = r_ivar_value(proudLock, "_proudLockContainerViewController");
    if (!r_is_objc_ptr(container) &&
        r_responds(proudLock, "proudLockContainerViewController")) {
        container = r_msg2_main(proudLock, "proudLockContainerViewController", 0, 0, 0, 0);
    }
    if (!r_is_objc_ptr(container)) {
        // Last resort: walk the cover sheet view tree for the icon class.
        uint64_t view = r_msg2_main(coverSheet, "view", 0, 0, 0, 0);
        uint64_t cls = r_class("SBUIProudLockIconView");
        uint64_t found[1] = {0};
        if (r_is_objc_ptr(view) && r_is_objc_ptr(cls) &&
            sb_collect_views_main(view, cls, found, 1) > 0) {
            printf("[LOCKGLYPH] diag: iconView via coverSheet tree walk\n");
            return found[0];
        }
        printf("[LOCKGLYPH] diag: proudLockContainerViewController missing\n");
        return 0;
    }
    uint64_t iconView = r_ivar_value(container, "_proudLockIconView");
    if (!r_is_objc_ptr(iconView) && r_responds(container, "_proudLockIconView")) {
        iconView = r_msg2_main(container, "_proudLockIconView", 0, 0, 0, 0);
    }
    if (!r_is_objc_ptr(iconView)) {
        // Last resort: walk the container's view tree for the icon view class.
        uint64_t view = r_msg2_main(container, "view", 0, 0, 0, 0);
        uint64_t cls = r_class("SBUIProudLockIconView");
        uint64_t found[1] = {0};
        if (r_is_objc_ptr(view) && r_is_objc_ptr(cls) &&
            sb_collect_views_main(view, cls, found, 1) > 0) {
            iconView = found[0];
        }
    }
    printf("[LOCKGLYPH] diag: manager=0x%llx coverSheet=0x%llx proudLock=0x%llx "
           "container=0x%llx iconView=0x%llx\n",
           (unsigned long long)manager, (unsigned long long)coverSheet,
           (unsigned long long)proudLock, (unsigned long long)container,
           (unsigned long long)iconView);
    return r_is_objc_ptr(iconView) ? iconView : 0;
}

// ---------------------------------------------------------------------------
// Media construction in SpringBoard
// ---------------------------------------------------------------------------

static bool lg_path_is_video(NSString *path)
{
    NSString *ext = path.pathExtension.lowercaseString;
    return [ext isEqualToString:@"mp4"] || [ext isEqualToString:@"mov"] ||
           [ext isEqualToString:@"m4v"];
}

static bool lg_path_is_animated(NSString *path)
{
    NSString *ext = path.pathExtension.lowercaseString;
    return [ext isEqualToString:@"gif"] || [ext isEqualToString:@"apng"] ||
           [ext isEqualToString:@"png"];
}

static uint64_t lg_remote_url(NSString *path)
{
    uint64_t pathStr = r_nsstr_retained(path.UTF8String);
    if (!r_is_objc_ptr(pathStr)) return 0;
    uint64_t url = r_msg2_main(r_class("NSURL"), "fileURLWithPath:", pathStr, 0, 0, 0);
    r_msg2(pathStr, "release", 0, 0, 0, 0);
    return r_is_objc_ptr(url) ? url : 0;
}

// Animated image via ImageIO frame extraction in SpringBoard. Returns a
// retained UIImage (animated when >1 frame), or 0.
static uint64_t lg_animated_image(NSString *path, double speed, bool loop)
{
    uint64_t url = lg_remote_url(path);
    if (!url) return 0;
    // CGImageSourceCreateWithURL is a C function; call it through dlsym.
    uint64_t source = r_dlsym_call(R_TIMEOUT, "CGImageSourceCreateWithURL",
                                   url, 0, 0, 0, 0, 0, 0, 0);
    if (!source) return 0;
    uint64_t count = r_dlsym_call(R_TIMEOUT, "CGImageSourceGetCount",
                                  source, 0, 0, 0, 0, 0, 0, 0);
    if (count == 0) {
        r_dlsym_call(R_TIMEOUT, "CFRelease", source, 0, 0, 0, 0, 0, 0, 0);
        return 0;
    }
    if (count > LG_MAX_FRAMES) count = LG_MAX_FRAMES;

    uint64_t arrayCls = r_class("NSMutableArray");
    uint64_t frames = r_is_objc_ptr(arrayCls)
        ? r_msg2_main(arrayCls, "array", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(frames)) {
        r_dlsym_call(R_TIMEOUT, "CFRelease", source, 0, 0, 0, 0, 0, 0, 0);
        return 0;
    }
    uint64_t uiImageCls = r_class("UIImage");
    for (uint64_t i = 0; i < count; i++) {
        uint64_t cgImage = r_dlsym_call(R_TIMEOUT, "CGImageSourceCreateImageAtIndex",
                                        source, i, 0, 0, 0, 0, 0, 0);
        if (!cgImage) continue;
        uint64_t image = r_msg2_main(uiImageCls, "imageWithCGImage:", cgImage, 0, 0, 0);
        r_dlsym_call(R_TIMEOUT, "CFRelease", cgImage, 0, 0, 0, 0, 0, 0, 0);
        if (r_is_objc_ptr(image)) {
            r_msg2_main(frames, "addObject:", image, 0, 0, 0);
        }
    }
    r_dlsym_call(R_TIMEOUT, "CFRelease", source, 0, 0, 0, 0, 0, 0, 0);

    uint64_t frameCount = r_msg2_main(frames, "count", 0, 0, 0, 0);
    if (frameCount == 0) return 0;
    if (frameCount == 1) {
        uint64_t image = r_msg2_main(frames, "objectAtIndex:", 0, 0, 0, 0);
        return r_is_objc_ptr(image)
            ? r_msg2_main(image, "retain", 0, 0, 0, 0) : 0;
    }
    double duration = (double)frameCount / 12.0; // 12 fps nominal
    if (speed > 0.05 && isfinite(speed)) duration /= speed;
    uint64_t image = r_msg2_main_raw(uiImageCls, "animatedImageWithImages:duration:",
                                     &frames, sizeof(frames),
                                     &duration, sizeof(duration),
                                     NULL, 0, NULL, 0);
    (void)loop; // UIImageView animationRepeatCount is set by the caller view
    return r_is_objc_ptr(image) ? r_msg2_main(image, "retain", 0, 0, 0, 0) : 0;
}

static uint64_t lg_still_image(NSString *path)
{
    uint64_t pathStr = r_nsstr_retained(path.UTF8String);
    if (!r_is_objc_ptr(pathStr)) return 0;
    uint64_t image = r_msg2_main(r_class("UIImage"), "imageWithContentsOfFile:",
                                 pathStr, 0, 0, 0);
    r_msg2(pathStr, "release", 0, 0, 0, 0);
    return r_is_objc_ptr(image) ? r_msg2_main(image, "retain", 0, 0, 0, 0) : 0;
}

// Frame-sequence directory: media path is a folder of still images
// (frame001.png, frame002.png, ...). Sorted by filename, played at
// 12fps nominal (speed multiplier applies). Classic LockGlyph themes
// shipped as image sequences; GIF/APNG remain supported as files.
static uint64_t lg_sequence_image(NSString *dirPath, double speed)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dirPath error:nil];
    NSMutableArray<NSString *> *frames = [NSMutableArray array];
    for (NSString *name in names) {
        NSString *ext = name.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"png"] || [ext isEqualToString:@"jpg"] ||
            [ext isEqualToString:@"jpeg"] || [ext isEqualToString:@"heic"])
            [frames addObject:name];
    }
    [frames sortUsingSelector:@selector(localizedStandardCompare:)];
    if (frames.count == 0) return 0;
    if (frames.count > LG_MAX_FRAMES)
        [frames removeObjectsInRange:NSMakeRange(LG_MAX_FRAMES, frames.count - LG_MAX_FRAMES)];

    uint64_t arrayCls = r_class("NSMutableArray");
    uint64_t remoteFrames = r_is_objc_ptr(arrayCls)
        ? r_msg2_main(arrayCls, "array", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(remoteFrames)) return 0;
    for (NSString *name in frames) {
        uint64_t image = lg_still_image([dirPath stringByAppendingPathComponent:name]);
        if (image) {
            r_msg2_main(remoteFrames, "addObject:", image, 0, 0, 0);
            r_msg2(image, "release", 0, 0, 0, 0);
        }
    }
    uint64_t frameCount = r_msg2_main(remoteFrames, "count", 0, 0, 0, 0);
    printf("[LOCKGLYPH] sequence %s: %llu frames\n",
           dirPath.UTF8String, (unsigned long long)frameCount);
    if (frameCount == 0) return 0;
    if (frameCount == 1) {
        uint64_t image = r_msg2_main(remoteFrames, "objectAtIndex:", 0, 0, 0, 0);
        return r_is_objc_ptr(image) ? r_msg2_main(image, "retain", 0, 0, 0, 0) : 0;
    }
    double duration = (double)frameCount / 12.0;
    if (speed > 0.05 && isfinite(speed)) duration /= speed;
    uint64_t image = r_msg2_main_raw(r_class("UIImage"),
        "animatedImageWithImages:duration:",
        &remoteFrames, sizeof(remoteFrames), &duration, sizeof(duration),
        NULL, 0, NULL, 0);
    return r_is_objc_ptr(image) ? r_msg2_main(image, "retain", 0, 0, 0, 0) : 0;
}

static uint64_t lg_symbol_image(const char *name, double size,
                                double r, double g, double b)
{
    uint64_t nameStr = r_nsstr_retained(name);
    if (!r_is_objc_ptr(nameStr)) return 0;
    uint64_t configCls = r_class("UIImageSymbolConfiguration");
    uint64_t config = 0;
    if (r_is_objc_ptr(configCls) &&
        r_responds(configCls, "configurationWithPointSize:weight:")) {
        uint64_t weight = 4; // UIImageSymbolWeightMedium-ish; raw value
        config = r_msg2_main_raw(configCls, "configurationWithPointSize:weight:",
                                 &size, sizeof(size),
                                 &weight, sizeof(weight),
                                 NULL, 0, NULL, 0);
    }
    uint64_t image = 0;
    uint64_t uiImageCls = r_class("UIImage");
    if (r_is_objc_ptr(config)) {
        image = r_msg2_main(uiImageCls, "systemImageNamed:withConfiguration:",
                            nameStr, config, 0, 0);
    }
    if (!r_is_objc_ptr(image)) {
        image = r_msg2_main(uiImageCls, "systemImageNamed:", nameStr, 0, 0, 0);
    }
    r_msg2(nameStr, "release", 0, 0, 0, 0);
    if (!r_is_objc_ptr(image)) return 0;
    // Tint: imageWithTintColor:renderingMode: (1 = alwaysOriginal)
    uint64_t colorCls = r_class("UIColor");
    uint64_t one = 0;
    double alpha = 1.0;
    uint64_t color = r_is_objc_ptr(colorCls)
        ? r_msg2_main_raw(colorCls, "colorWithRed:green:blue:alpha:",
                          &r, sizeof(r), &g, sizeof(g),
                          &b, sizeof(b), &alpha, sizeof(alpha))
        : 0;
    (void)one;
    if (r_is_objc_ptr(color) && r_responds(image, "imageWithTintColor:renderingMode:")) {
        uint64_t mode = 1;
        uint64_t tinted = r_msg2_main(image, "imageWithTintColor:renderingMode:",
                                      color, mode, 0, 0);
        if (r_is_objc_ptr(tinted)) image = tinted;
    }
    return r_msg2_main(image, "retain", 0, 0, 0, 0);
}

// Build one state's overlay view. Returns retained view, and optionally the
// video player (retained) for play/pause observers.
static uint64_t lg_make_state_view(LGState state, NSString *mediaPath,
                                   LockGlyphConfig config, double size,
                                   uint64_t *outPlayer, uint64_t *outLooper)
{
    if (outPlayer) *outPlayer = 0;
    if (outLooper) *outLooper = 0;

    if (mediaPath && lg_path_is_video(mediaPath)) {
        uint64_t avf = r_alloc_str("/System/Library/Frameworks/AVFoundation.framework/AVFoundation");
        if (avf) {
            r_dlsym_call(R_TIMEOUT, "dlopen", avf, 2, 0, 0, 0, 0, 0, 0);
            r_free(avf);
        }
        uint64_t url = lg_remote_url(mediaPath);
        uint64_t item = url ? r_msg2_main(r_class("AVPlayerItem"),
                                          "playerItemWithURL:", url, 0, 0, 0) : 0;
        uint64_t playerCls = r_class("AVQueuePlayer");
        if (!r_is_objc_ptr(playerCls)) playerCls = r_class("AVPlayer");
        uint64_t player = (r_is_objc_ptr(item) && r_is_objc_ptr(playerCls))
            ? r_msg2_main(playerCls, "playerWithPlayerItem:", item, 0, 0, 0) : 0;
        if (r_is_objc_ptr(player)) {
            double zero = 0.0;
            r_msg2_main_raw(player, "setVolume:", &zero, sizeof(zero),
                            NULL, 0, NULL, 0, NULL, 0);
            if (r_responds(player, "setMuted:"))
                r_msg2_main(player, "setMuted:", 1, 0, 0, 0);
            r_msg2_main(player, "setPreventsDisplaySleepDuringVideoPlayback:",
                        0, 0, 0, 0);
            // Loop off: hold the last frame at item end
            // (AVPlayerActionAtItemEndPause = 1) instead of the
            // queue player's Advance dropping the only item. Loop
            // on: the looper below owns the item end.
            if (!config.loop && r_responds(player, "setActionAtItemEnd:"))
                r_msg2_main(player, "setActionAtItemEnd:", 1, 0, 0, 0);
            uint64_t looper = 0;
            if (config.loop) {
                uint64_t looperCls = r_class("AVPlayerLooper");
                if (r_is_objc_ptr(looperCls)) {
                    looper = r_msg2_main(looperCls,
                                         "playerLooperWithPlayer:templateItem:",
                                         player, item, 0, 0);
                }
            }
            uint64_t layer = r_msg2_main(r_class("AVPlayerLayer"),
                                         "playerLayerWithPlayer:", player, 0, 0, 0);
            if (r_is_objc_ptr(layer)) {
                uint64_t gravity = r_nsstr_retained("AVLayerVideoGravityResizeAspect");
                if (r_is_objc_ptr(gravity)) {
                    r_msg2_main(layer, "setVideoGravity:", gravity, 0, 0, 0);
                    r_msg2(gravity, "release", 0, 0, 0, 0);
                }
                // Transparent background so HEVC-alpha / letterboxed video
                // does not paint a black box over the wallpaper.
                r_msg2_main(layer, "setOpaque:", 0, 0, 0, 0);
                uint64_t viewCls = r_class("UIView");
                uint64_t view = r_msg2_main(viewCls, "alloc", 0, 0, 0, 0);
                view = r_is_objc_ptr(view)
                    ? r_msg2_main(view, "init", 0, 0, 0, 0) : 0;
                if (r_is_objc_ptr(view)) {
                    uint64_t viewLayer = r_msg2_main(view, "layer", 0, 0, 0, 0);
                    if (r_is_objc_ptr(viewLayer)) {
                        r_msg2_main(viewLayer, "addSublayer:", layer, 0, 0, 0);
                    }
                    if (outPlayer) *outPlayer = r_msg2_main(player, "retain", 0, 0, 0, 0);
                    if (outLooper && r_is_objc_ptr(looper)) {
                        *outLooper = r_msg2_main(looper, "retain", 0, 0, 0, 0);
                    }
                    printf("[LOCKGLYPH] state %s: video %s\n",
                           kLGStateNames[state], mediaPath.UTF8String);
                    return view;
                }
            }
        }
        printf("[LOCKGLYPH] state %s: video failed, falling back to glyph\n",
               kLGStateNames[state]);
        mediaPath = nil;
    }

    uint64_t image = 0;
    if (mediaPath) {
        BOOL isDir = NO;
        [[NSFileManager defaultManager] fileExistsAtPath:mediaPath isDirectory:&isDir];
        image = isDir ? lg_sequence_image(mediaPath, config.speed)
            : lg_path_is_animated(mediaPath)
            ? lg_animated_image(mediaPath, config.speed, config.loop)
            : lg_still_image(mediaPath);
        if (!image) {
            printf("[LOCKGLYPH] state %s: image load failed (%s), falling back\n",
                   kLGStateNames[state], mediaPath.UTF8String);
        }
    }
    if (!image) {
        const char *symbol = "lock.fill";
        double r = config.tintRed, g = config.tintGreen, b = config.tintBlue;
        if (r == 0 && g == 0 && b == 0) { r = g = b = 1.0; }
        if (state == LGStateSuccess) {
            symbol = "checkmark.circle.fill";
            if (config.tintRed == 0 && config.tintGreen == 0 && config.tintBlue == 0) {
                r = 0.2; g = 0.85; b = 0.35;
            }
        } else if (state == LGStateFailure) {
            symbol = "xmark.circle.fill";
            if (config.tintRed == 0 && config.tintGreen == 0 && config.tintBlue == 0) {
                r = 0.95; g = 0.3; b = 0.25;
            }
        }
        image = lg_symbol_image(symbol, size * 0.8, r, g, b);
    }
    if (!image) return 0;

    uint64_t viewCls = r_class("UIImageView");
    uint64_t view = r_msg2_main(viewCls, "alloc", 0, 0, 0, 0);
    view = r_is_objc_ptr(view) ? r_msg2_main(view, "initWithImage:", image, 0, 0, 0) : 0;
    r_msg2_main(image, "release", 0, 0, 0, 0);
    if (!r_is_objc_ptr(view)) return 0;
    // contentMode = scaleAspectFit (1), clipsToBounds off, no interaction.
    r_msg2_main(view, "setContentMode:", 1, 0, 0, 0);
    r_msg2_main(view, "setUserInteractionEnabled:", 0, 0, 0, 0);
    if (!config.loop && r_responds(view, "setAnimationRepeatCount:")) {
        uint64_t once = 1;
        r_msg2_main(view, "setAnimationRepeatCount:", once, 0, 0, 0);
    }
    printf("[LOCKGLYPH] state %s: image view ready\n", kLGStateNames[state]);
    return view;
}

// Pulse animation for the scanning state (built-in and image media alike).
static void lg_add_pulse(uint64_t view, double speed)
{
    uint64_t layer = r_msg2_main(view, "layer", 0, 0, 0, 0);
    if (!r_is_objc_ptr(layer)) return;
    uint64_t animCls = r_class("CABasicAnimation");
    uint64_t keyPath = r_nsstr_retained("transform.scale");
    if (!r_is_objc_ptr(animCls) || !r_is_objc_ptr(keyPath)) {
        if (r_is_objc_ptr(keyPath)) r_msg2(keyPath, "release", 0, 0, 0, 0);
        return;
    }
    uint64_t anim = r_msg2_main(animCls, "animationWithKeyPath:", keyPath, 0, 0, 0);
    r_msg2(keyPath, "release", 0, 0, 0, 0);
    if (!r_is_objc_ptr(anim)) return;
    double from = 1.0, to = 1.12;
    uint64_t numberCls = r_class("NSNumber");
    uint64_t fromNum = r_msg2_main_raw(numberCls, "numberWithDouble:",
                                       &from, sizeof(from), NULL, 0, NULL, 0, NULL, 0);
    uint64_t toNum = r_msg2_main_raw(numberCls, "numberWithDouble:",
                                     &to, sizeof(to), NULL, 0, NULL, 0, NULL, 0);
    if (r_is_objc_ptr(fromNum)) r_msg2_main(anim, "setFromValue:", fromNum, 0, 0, 0);
    if (r_is_objc_ptr(toNum)) r_msg2_main(anim, "setToValue:", toNum, 0, 0, 0);
    double duration = 0.55;
    if (speed > 0.05 && isfinite(speed)) duration /= speed;
    r_msg2_main_raw(anim, "setDuration:", &duration, sizeof(duration),
                    NULL, 0, NULL, 0, NULL, 0);
    r_msg2_main(anim, "setAutoreverses:", 1, 0, 0, 0);
    double huge = 1.0e30;
    r_msg2_main_raw(anim, "setRepeatCount:", &huge, sizeof(huge),
                    NULL, 0, NULL, 0, NULL, 0);
    uint64_t animKey = r_nsstr_retained("cyanideLockGlyphPulse");
    if (r_is_objc_ptr(animKey)) {
        r_msg2_main(layer, "addAnimation:forKey:", anim, animKey, 0, 0);
        r_msg2(animKey, "release", 0, 0, 0, 0);
    }
}

// ---------------------------------------------------------------------------
// Apply / stop
// ---------------------------------------------------------------------------

static bool lg_stop_locked(uint64_t iconView)
{
    uint64_t state = lg_assoc_get(iconView, "cyanideLockGlyphState");
    if (!state) return true;
    uint64_t observers = lg_dict_get(state, "observers");
    uint64_t centerCls = r_class("NSNotificationCenter");
    uint64_t center = r_is_objc_ptr(centerCls)
        ? r_msg2_main(centerCls, "defaultCenter", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(observers) && r_is_objc_ptr(center)) {
        uint64_t count = r_msg2_main(observers, "count", 0, 0, 0, 0);
        for (uint64_t i = 0; i < count && i < 256; i++) {
            uint64_t inv = r_msg2_main(observers, "objectAtIndex:", i, 0, 0, 0);
            if (r_is_objc_ptr(inv)) {
                r_msg2_main(center, "removeObserver:", inv, 0, 0, 0);
            }
        }
    }
    for (int s = 0; s < LGStateCount; s++) {
        char key[32];
        snprintf(key, sizeof(key), "view%d", s);
        uint64_t view = lg_dict_get(state, key);
        if (r_is_objc_ptr(view)) {
            // Hide, drop the pulse animation, then detach: no state
            // view stays in the icon view after stop.
            r_msg2_main(view, "setHidden:", 1, 0, 0, 0);
            uint64_t layer = r_msg2_main(view, "layer", 0, 0, 0, 0);
            if (r_is_objc_ptr(layer) && r_responds(layer, "removeAllAnimations"))
                r_msg2_main(layer, "removeAllAnimations", 0, 0, 0, 0);
            r_msg2_main(view, "removeFromSuperview", 0, 0, 0, 0);
        }
        snprintf(key, sizeof(key), "player%d", s);
        uint64_t player = lg_dict_get(state, key);
        if (r_is_objc_ptr(player)) {
            r_msg2_main(player, "pause", 0, 0, 0, 0);
            // Drop the item (after the view is detached) so decoding
            // ends with stop instead of at dictionary deallocation.
            if (r_responds(player, "replaceCurrentItemWithPlayerItem:"))
                r_msg2_main(player, "replaceCurrentItemWithPlayerItem:", 0, 0, 0, 0);
        }
        snprintf(key, sizeof(key), "looper%d", s);
        uint64_t looper = lg_dict_get(state, key);
        if (r_is_objc_ptr(looper) && r_responds(looper, "disableLooping")) {
            r_msg2_main(looper, "disableLooping", 0, 0, 0, 0);
        }
    }
    // A success sound already playing must not outlive stop/re-apply;
    // removing the observers above only stops future triggers.
    uint64_t soundPlayer = lg_dict_get(state, "soundPlayer");
    if (r_is_objc_ptr(soundPlayer) && r_responds(soundPlayer, "stop")) {
        r_msg2_main(soundPlayer, "stop", 0, 0, 0, 0);
    }
    uint64_t lockView = lg_dict_get(state, "origLockView");
    if (r_is_objc_ptr(lockView)) {
        double alpha = 1.0;
        uint64_t saved = lg_dict_get(state, "origAlpha");
        if (r_is_objc_ptr(saved) && r_responds(saved, "doubleValue")) {
            r_msg2_main_struct_ret(saved, "doubleValue", &alpha, sizeof(alpha),
                                   NULL, 0, NULL, 0, NULL, 0, NULL, 0);
        }
        r_msg2_main_raw(lockView, "setAlpha:", &alpha, sizeof(alpha),
                        NULL, 0, NULL, 0, NULL, 0);
        // Restore hidden too (state written before origHidden existed
        // only ever set alpha, so the stock value there is visible).
        double hidden = 0.0;
        uint64_t savedHidden = lg_dict_get(state, "origHidden");
        if (r_is_objc_ptr(savedHidden) && r_responds(savedHidden, "doubleValue")) {
            r_msg2_main_struct_ret(savedHidden, "doubleValue", &hidden, sizeof(hidden),
                                   NULL, 0, NULL, 0, NULL, 0, NULL, 0);
        }
        if (r_responds(lockView, "setHidden:"))
            r_msg2_main(lockView, "setHidden:", hidden != 0.0 ? 1 : 0, 0, 0, 0);
    }
    lg_assoc_set(iconView, "cyanideLockGlyphState", 0);
    return true;
}

bool lockglyph_stop_in_session(void)
{
    uint64_t iconView = lg_proud_lock_icon_view();
    if (!iconView) {
        printf("[LOCKGLYPH] stop: icon view missing (already gone?)\n");
        return false;
    }
    bool ok = lg_stop_locked(iconView);
    log_user("[LOCKGLYPH] stopped.\n");
    return ok;
}

void lockglyph_forget_remote_state(void)
{
    // State lives in SpringBoard; nothing app-side to forget.
}

bool lockglyph_apply_in_session(LockGlyphConfig config)
{
    double size = config.size > 8 ? config.size : 64.0;
    if (size > 400) size = 400;
    double alpha = (config.alpha > 0 && config.alpha <= 1) ? config.alpha : 1.0;
    double speed = (config.speed > 0.05 && isfinite(config.speed)) ? config.speed : 1.0;
    config.speed = speed;

    uint64_t iconView = lg_proud_lock_icon_view();
    if (!iconView) {
        log_user("[LOCKGLYPH] Proud lock icon view not found; nothing changed.\n");
        return false;
    }
    lg_stop_locked(iconView);

    // Icon view bounds for centering.
    struct { double x, y, w, h; } bounds = {0, 0, 0, 0};
    r_msg2_main_struct_ret(iconView, "bounds", &bounds, sizeof(bounds),
                           NULL, 0, NULL, 0, NULL, 0, NULL, 0);
    double cx = bounds.w > 0 ? bounds.x + bounds.w / 2 : size / 2;
    double cy = bounds.h > 0 ? bounds.y + bounds.h / 2 : size / 2;
    struct { double x, y, w, h; } frame = {
        cx - size / 2, cy - size / 2 + config.offsetY, size, size,
    };
    printf("[LOCKGLYPH] diag: iconBounds=%.0fx%.0f frame=%.0f,%.0f %.0fx%.0f\n",
           bounds.w, bounds.h, frame.x, frame.y, frame.w, frame.h);

    NSString *paths[LGStateCount] = {
        config.idleMediaPath, config.scanningMediaPath,
        config.successMediaPath, config.failureMediaPath,
    };
    // Fallback chain: state -> idle -> built-in.
    for (int s = 1; s < LGStateCount; s++) {
        if (!paths[s]) paths[s] = paths[LGStateIdle];
    }

    uint64_t dictCls = r_class("NSMutableDictionary");
    uint64_t state = r_is_objc_ptr(dictCls)
        ? r_msg2_main(dictCls, "dictionary", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(state)) return false;
    uint64_t retainedState = r_msg2_main(state, "retain", 0, 0, 0, 0);
    if (r_is_objc_ptr(retainedState)) state = retainedState;

    uint64_t arrayCls = r_class("NSMutableArray");
    uint64_t observers = r_is_objc_ptr(arrayCls)
        ? r_msg2_main(arrayCls, "array", 0, 0, 0, 0) : 0;
    lg_dict_set(state, "observers", observers);

    uint64_t views[LGStateCount] = {0};
    uint64_t players[LGStateCount] = {0};
    bool anyView = false;
    for (int s = 0; s < LGStateCount; s++) {
        uint64_t player = 0, looper = 0;
        uint64_t view = lg_make_state_view((LGState)s, paths[s], config, size,
                                           &player, &looper);
        views[s] = view;
        players[s] = player;
        if (!r_is_objc_ptr(view)) continue;
        anyView = true;
        r_msg2_main_raw(view, "setFrame:", &frame, sizeof(frame),
                        NULL, 0, NULL, 0, NULL, 0);
        r_msg2_main_raw(view, "setAlpha:", &alpha, sizeof(alpha),
                        NULL, 0, NULL, 0, NULL, 0);
        r_msg2_main(view, "setUserInteractionEnabled:", 0, 0, 0, 0);
        // Fixed-size, centred frame: flexible margins on all four
        // sides (1|4|8|32) keep it centred when the icon view is
        // resized/rotated, instead of the absolute frame drifting.
        if (r_responds(view, "setAutoresizingMask:"))
            r_msg2_main(view, "setAutoresizingMask:", 1 | 4 | 8 | 32, 0, 0, 0);
        // Video layer must fill the view.
        if (r_is_objc_ptr(player)) {
            uint64_t viewLayer = r_msg2_main(view, "layer", 0, 0, 0, 0);
            uint64_t sublayers = r_is_objc_ptr(viewLayer)
                ? r_msg2_main(viewLayer, "sublayers", 0, 0, 0, 0) : 0;
            uint64_t count = r_is_objc_ptr(sublayers)
                ? r_msg2_main(sublayers, "count", 0, 0, 0, 0) : 0;
            if (count > 0) {
                uint64_t playerLayer = r_msg2_main(sublayers, "objectAtIndex:", 0, 0, 0, 0);
                if (r_is_objc_ptr(playerLayer)) {
                    struct { double x, y, w, h; } layerFrame = {0, 0, size, size};
                    r_msg2_main_raw(playerLayer, "setFrame:",
                                    &layerFrame, sizeof(layerFrame),
                                    NULL, 0, NULL, 0, NULL, 0);
                }
            }
        }
        r_msg2_main(view, "setHidden:", s == LGStateIdle ? 0 : 1, 0, 0, 0);
        r_msg2_main(iconView, "addSubview:", view, 0, 0, 0);
        char key[32];
        snprintf(key, sizeof(key), "view%d", s);
        lg_dict_set(state, key, view);
        snprintf(key, sizeof(key), "player%d", s);
        lg_dict_set(state, key, player);
        snprintf(key, sizeof(key), "looper%d", s);
        lg_dict_set(state, key, looper);
        r_msg2_main(view, "release", 0, 0, 0, 0);
        if (r_is_objc_ptr(player)) r_msg2_main(player, "release", 0, 0, 0, 0);
        if (r_is_objc_ptr(looper)) r_msg2_main(looper, "release", 0, 0, 0, 0);
    }
    if (!anyView) {
        log_user("[LOCKGLYPH] Could not build any glyph view; nothing changed.\n");
        r_msg2_main(state, "release", 0, 0, 0, 0);
        return false;
    }
    if (r_is_objc_ptr(views[LGStateScanning])) {
        lg_add_pulse(views[LGStateScanning], speed);
    }

    // Hide the stock glyph (the _lockView subview), saving its alpha.
    if (config.hideOriginal) {
        uint64_t lockView = r_ivar_value(iconView, "_lockView");
        if (r_is_objc_ptr(lockView)) {
            double origAlpha = 1.0;
            r_msg2_main_struct_ret(lockView, "alpha", &origAlpha, sizeof(origAlpha),
                                   NULL, 0, NULL, 0, NULL, 0, NULL, 0);
            uint64_t numberCls = r_class("NSNumber");
            uint64_t saved = r_msg2_main_raw(numberCls, "numberWithDouble:",
                                             &origAlpha, sizeof(origAlpha),
                                             NULL, 0, NULL, 0, NULL, 0);
            lg_dict_set(state, "origLockView", lockView);
            lg_dict_set(state, "origAlpha", saved);
            double origHidden = (r_responds(lockView, "isHidden") &&
                                 r_msg2_main(lockView, "isHidden", 0, 0, 0, 0)) ? 1.0 : 0.0;
            uint64_t savedHidden = r_msg2_main_raw(numberCls, "numberWithDouble:",
                                                   &origHidden, sizeof(origHidden),
                                                   NULL, 0, NULL, 0, NULL, 0);
            lg_dict_set(state, "origHidden", savedHidden);
            double zero = 0.0;
            r_msg2_main_raw(lockView, "setAlpha:", &zero, sizeof(zero),
                            NULL, 0, NULL, 0, NULL, 0);
            if (r_responds(lockView, "setHidden:"))
                r_msg2_main(lockView, "setHidden:", 1, 0, 0, 0);
        }
    }

    // Success sound.
    uint64_t soundPlayer = 0;
    if (config.soundPath) {
        uint64_t url = lg_remote_url(config.soundPath);
        uint64_t playerCls = r_class("AVAudioPlayer");
        if (url && r_is_objc_ptr(playerCls)) {
            uint64_t alloc = r_msg2_main(playerCls, "alloc", 0, 0, 0, 0);
            soundPlayer = r_is_objc_ptr(alloc)
                ? r_msg2_main(alloc, "initWithContentsOfURL:error:", url, 0, 0, 0) : 0;
            if (r_is_objc_ptr(soundPlayer)) {
                // Explicit full volume (AVAudioPlayer volume is a
                // float; no volume setting exists in the UI).
                float volume = 1.0f;
                if (r_responds(soundPlayer, "setVolume:"))
                    r_msg2_main_raw(soundPlayer, "setVolume:", &volume,
                                    sizeof(volume), NULL, 0, NULL, 0, NULL, 0);
                r_msg2_main(soundPlayer, "prepareToPlay", 0, 0, 0, 0);
                lg_dict_set(state, "soundPlayer", soundPlayer);
            }
        }
    }

    // State transition observers. For each trigger: show one state view,
    // hide the rest, play/pause videos accordingly.
    struct { const char *name; int show; } triggers[] = {
        { "SBLockScreenUndimmedNotification", LGStateScanning },
        { "SBLockScreenDimmedNotification", LGStateIdle },
        { "_UISystemApplicationWillLockNotification", LGStateIdle },
        { "__UISystemApplicationWillLockNotification", LGStateIdle },
        { "SBLockScreenUIWillLockNotification", LGStateIdle },
        { "_UISystemApplicationDidUnlockNotification", LGStateSuccess },
        { "__UISystemApplicationDidUnlockNotification", LGStateSuccess },
        { "SBLockScreenManagerUnlockAnimationDidFinish", LGStateSuccess },
        { "SBLockScreenPasscodeUIVisibilityUpdatedNotification", LGStateFailure },
    };
    bool observersOK = true;
    for (size_t t = 0; t < sizeof(triggers) / sizeof(triggers[0]); t++) {
        for (int s = 0; s < LGStateCount; s++) {
            if (!r_is_objc_ptr(views[s])) continue;
            uint64_t hidden = (s == triggers[t].show) ? 0 : 1;
            uint64_t inv = lg_invocation(views[s], "setHidden:", hidden, true);
            observersOK &= lg_register_observer(inv, triggers[t].name, observers);
            if (r_is_objc_ptr(inv)) r_msg2_main(inv, "release", 0, 0, 0, 0);
            if (r_is_objc_ptr(players[s])) {
                const char *sel = (s == triggers[t].show) ? "play" : "pause";
                uint64_t pinv = lg_invocation(players[s], sel, 0, false);
                observersOK &= lg_register_observer(pinv, triggers[t].name, observers);
                if (r_is_objc_ptr(pinv)) r_msg2_main(pinv, "release", 0, 0, 0, 0);
            }
        }
        if (triggers[t].show == LGStateSuccess && r_is_objc_ptr(soundPlayer)) {
            uint64_t inv = lg_invocation(soundPlayer, "play", 0, false);
            observersOK &= lg_register_observer(inv, triggers[t].name, observers);
            if (r_is_objc_ptr(inv)) r_msg2_main(inv, "release", 0, 0, 0, 0);
        }
    }

    lg_assoc_set(iconView, "cyanideLockGlyphState", state);
    r_msg2_main(state, "release", 0, 0, 0, 0);
    printf("[LOCKGLYPH] applied size=%.0f alpha=%.2f speed=%.2f observers=%d\n",
           size, alpha, speed, observersOK);
    log_user("[LOCKGLYPH] LockGlyph active. Lock the device to see it.\n");
    return true;
}
