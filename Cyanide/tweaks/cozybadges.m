//
//  cozybadges.m
//  Cyanide
//
//  See cozybadges.h. Clean reimplementation of NoisyFlake's CozyBadges for
//  Cyanide's RemoteCall model; no upstream code is copied.
//
//  MIT License
//  Copyright (c) 2023 NoisyFlake
//  Permission is hereby granted, free of charge, to any person obtaining a
//  copy of this software and associated documentation files (the
//  "Software"), to deal in the Software without restriction, including
//  without limitation the rights to use, copy, modify, merge, publish,
//  distribute, sublicense, and/or sell copies of the Software, and to
//  permit persons to whom the Software is furnished to do so, subject to
//  the following conditions: The above copyright notice and this
//  permission notice shall be included in all copies or substantial
//  portions of the Software. THE SOFTWARE IS PROVIDED "AS IS", WITHOUT
//  WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO
//  THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE
//  AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
//  HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
//  IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR
//  IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//
//  Reach (iOS 27.0.1 / 24A446, verified against the extracted SpringBoard
//  and SpringBoardHome binaries and class-dumped headers):
//    SBIconView icon / labelView / iconLabelAlpha / iconAccessoryAlpha
//    SBIcon badgeValue / badgeNumberOrString / displayName
//    SBApplicationIcon application -> SBApplication bundleIdentifier
//    SBIconControllerIconBadgeVisibilityDidChangeNotification (SpringBoard)
//  The 27 label is image-based (SBIconLabelView image), so the pill is
//  our own UILabel in the label area rather than a restyled stock label;
//  the stock badge is suppressed with iconAccessoryAlpha (falling back to
//  hiding the accessory view when that selector is absent).
//

#import "cozybadges.h"
#import "remote_objc.h"
#import "sb_walk.h"
#import "../LogTextView.h"
#import "../TaskRop/RemoteCall.h"

#import <ImageIO/ImageIO.h>
#import <math.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>

#define CB_VIEW_CAP 1024
#define CB_LIST_CAP 64
#define CB_REPAIR_INTERVAL 30.0
#define CB_PNG_CAP (2 * 1024 * 1024)

// ---------------------------------------------------------------------------
// Small remote helpers (same shapes as lockglyph / themer / shylabels)
// ---------------------------------------------------------------------------

static uint64_t cb_state_owner(void)
{
    uint64_t appCls = r_class("UIApplication");
    if (!r_is_objc_ptr(appCls)) return 0;
    uint64_t app = r_msg2_main(appCls, "sharedApplication", 0, 0, 0, 0);
    return r_is_objc_ptr(app) ? app : 0;
}

static uint64_t cb_assoc_get(uint64_t owner, const char *keyName)
{
    uint64_t key = r_sel(keyName);
    if (!r_is_objc_ptr(owner) || !key) return 0;
    uint64_t value = r_dlsym_call(R_TIMEOUT, "objc_getAssociatedObject",
                                  owner, key, 0, 0, 0, 0, 0, 0);
    return r_is_objc_ptr(value) ? value : 0;
}

static void cb_assoc_set(uint64_t owner, const char *keyName, uint64_t value)
{
    uint64_t key = r_sel(keyName);
    if (!r_is_objc_ptr(owner) || !key) return;
    r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject",
                 owner, key, value, 1 /* RETAIN_NONATOMIC */, 0, 0, 0, 0);
}

static uint64_t cb_dict_get(uint64_t dict, const char *keyName)
{
    if (!r_is_objc_ptr(dict)) return 0;
    uint64_t key = r_nsstr_retained(keyName);
    if (!r_is_objc_ptr(key)) return 0;
    uint64_t value = r_msg2_main(dict, "objectForKey:", key, 0, 0, 0);
    r_msg2(key, "release", 0, 0, 0, 0);
    return r_is_objc_ptr(value) ? value : 0;
}

static void cb_dict_set(uint64_t dict, const char *keyName, uint64_t value)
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

typedef struct {
    const void *ptr;
    size_t size;
} CBArg;

// Retained (+1) NSInvocation of selName on target with args copied in at
// index 2... Caller releases. Returns 0 when the target does not respond.
static uint64_t cb_invocation(uint64_t target, const char *selName,
                              const CBArg *args, int argCount)
{
    if (!r_is_objc_ptr(target) || !selName || !r_responds(target, selName)) {
        return 0;
    }
    uint64_t sel = r_sel(selName);
    if (!sel) return 0;
    uint64_t signature = r_msg2_main(target, "methodSignatureForSelector:",
                                     sel, 0, 0, 0);
    if (!r_is_objc_ptr(signature)) return 0;
    uint64_t invCls = r_class("NSInvocation");
    uint64_t invocation = r_is_objc_ptr(invCls)
        ? r_msg2_main(invCls, "invocationWithMethodSignature:", signature,
                      0, 0, 0)
        : 0;
    if (!r_is_objc_ptr(invocation)) return 0;
    uint64_t retained = r_msg2_main(invocation, "retain", 0, 0, 0, 0);
    if (r_is_objc_ptr(retained)) invocation = retained;
    r_msg2_main(invocation, "setTarget:", target, 0, 0, 0);
    r_msg2_main(invocation, "setSelector:", sel, 0, 0, 0);
    for (int i = 0; i < argCount; i++) {
        uint64_t buf = r_dlsym_call(R_TIMEOUT, "malloc",
                                    args[i].size < 8 ? 8 : args[i].size,
                                    0, 0, 0, 0, 0, 0, 0);
        if (!buf) {
            r_msg2_main(invocation, "release", 0, 0, 0, 0);
            return 0;
        }
        bool wrote = args[i].size <= 8
            ? remote_write64(buf, *(const uint64_t *)args[i].ptr)
            : remote_write(buf, args[i].ptr, args[i].size);
        if (!wrote) {
            r_free(buf);
            r_msg2_main(invocation, "release", 0, 0, 0, 0);
            return 0;
        }
        r_msg2_main(invocation, "setArgument:atIndex:", buf,
                    (uint64_t)(2 + i), 0, 0);
        r_free(buf);
    }
    r_msg2_main(invocation, "retainArguments", 0, 0, 0, 0);
    return invocation;
}

// Retained (+1) NSMutableArray, optionally seeded. Caller releases.
static uint64_t cb_remote_array(const uint64_t *items, int count)
{
    uint64_t arrayCls = r_class("NSMutableArray");
    uint64_t array = r_is_objc_ptr(arrayCls)
        ? r_msg2_main(arrayCls, "array", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(array)) return 0;
    uint64_t retained = r_msg2_main(array, "retain", 0, 0, 0, 0);
    if (r_is_objc_ptr(retained)) array = retained;
    for (int i = 0; i < count; i++) {
        if (r_is_objc_ptr(items[i])) {
            r_msg2_main(array, "addObject:", items[i], 0, 0, 0);
        }
    }
    return array;
}

static void cb_array_add(uint64_t array, uint64_t item)
{
    if (r_is_objc_ptr(array) && r_is_objc_ptr(item)) {
        r_msg2_main(array, "addObject:", item, 0, 0, 0);
    }
}

static uint64_t cb_msg0_main(uint64_t obj, const char *selName)
{
    if (!r_is_objc_ptr(obj) || !r_responds(obj, selName)) return 0;
    uint64_t value = r_msg2_main(obj, selName, 0, 0, 0, 0);
    return r_is_objc_ptr(value) ? value : 0;
}

static double cb_read_double(uint64_t obj, const char *selName, double fallback)
{
    if (!r_is_objc_ptr(obj) || !r_responds(obj, selName)) return fallback;
    double value = fallback;
    if (!r_msg2_main_struct_ret(obj, selName, &value, sizeof(value),
                                NULL, 0, NULL, 0, NULL, 0, NULL, 0)) {
        return fallback;
    }
    return isfinite(value) ? value : fallback;
}

typedef struct { double x, y, w, h; } CBRect;

static bool cb_read_rect(uint64_t obj, const char *selName, CBRect *out)
{
    if (!r_is_objc_ptr(obj) || !r_responds(obj, selName)) return false;
    CBRect rect = {0, 0, 0, 0};
    if (!r_msg2_main_struct_ret(obj, selName, &rect, sizeof(rect),
                                NULL, 0, NULL, 0, NULL, 0, NULL, 0)) {
        return false;
    }
    if (!isfinite(rect.x) || !isfinite(rect.y) ||
        !isfinite(rect.w) || !isfinite(rect.h)) {
        return false;
    }
    *out = rect;
    return true;
}

static uint64_t cb_number_double(double value)
{
    uint64_t numberCls = r_class("NSNumber");
    if (!r_is_objc_ptr(numberCls)) return 0;
    return r_msg2_main_raw(numberCls, "numberWithDouble:",
                           &value, sizeof(value),
                           NULL, 0, NULL, 0, NULL, 0);
}

static uint64_t cb_color(double r, double g, double b, double a)
{
    uint64_t colorCls = r_class("UIColor");
    if (!r_is_objc_ptr(colorCls) ||
        !r_responds(colorCls, "colorWithRed:green:blue:alpha:")) {
        return 0;
    }
    return r_msg2_main_raw(colorCls, "colorWithRed:green:blue:alpha:",
                           &r, sizeof(r), &g, sizeof(g),
                           &b, sizeof(b), &a, sizeof(a));
}

static double cb_clamp01(double value, double fallback)
{
    if (!isfinite(value)) return fallback;
    if (value < 0) return 0;
    if (value > 1) return 1;
    return value;
}

// ---------------------------------------------------------------------------
// Icon view collection (same walk as themer / shylabels)
// ---------------------------------------------------------------------------

static uint64_t cb_icon_manager(void)
{
    uint64_t controllerCls = r_class("SBIconController");
    uint64_t controller = r_is_objc_ptr(controllerCls)
        ? cb_msg0_main(controllerCls, "sharedInstance") : 0;
    return cb_msg0_main(controller, "iconManager");
}

static int cb_collect_icon_views(bool includeDock, uint64_t *out,
                                 bool *isDock, int cap)
{
    uint64_t listCls = r_class("SBIconListView");
    uint64_t iconViewCls = r_class("SBIconView");
    if (!r_is_objc_ptr(listCls) || !r_is_objc_ptr(iconViewCls)) return 0;

    uint64_t manager = cb_icon_manager();
    uint64_t dockList = cb_msg0_main(manager, "dockListView");

    uint64_t lists[CB_LIST_CAP] = {0};
    int listCount = sb_collect_views_in_windows_main(listCls, lists,
                                                     CB_LIST_CAP);
    bool dockSeen = false;
    for (int i = 0; i < listCount; i++) {
        if (dockList && lists[i] == dockList) dockSeen = true;
    }
    if (dockList && !dockSeen && listCount < CB_LIST_CAP) {
        lists[listCount++] = dockList;
    }

    int count = 0;
    for (int i = 0; i < listCount && count < cap; i++) {
        bool listIsDock = dockList && lists[i] == dockList;
        if (listIsDock && !includeDock) continue;
        uint64_t views[256] = {0};
        int n = sb_collect_views_main(lists[i], iconViewCls, views, 256);
        for (int j = 0; j < n && count < cap; j++) {
            if (!r_is_objc_ptr(views[j])) continue;
            bool duplicate = false;
            for (int k = 0; k < count; k++) {
                if (out[k] == views[j]) { duplicate = true; break; }
            }
            if (duplicate) continue;
            out[count] = views[j];
            if (isDock) isDock[count] = listIsDock;
            count++;
        }
    }
    printf("[COZYBADGES] diag: lists=%d dockList=0x%llx iconViews=%d\n",
           listCount, (unsigned long long)dockList, count);
    return count;
}

// ---------------------------------------------------------------------------
// Per-icon facts
// ---------------------------------------------------------------------------

static bool cb_read_nsstring_sel(uint64_t obj, const char *selName,
                                 char *out, size_t outLen)
{
    if (out && outLen) out[0] = '\0';
    uint64_t str = cb_msg0_main(obj, selName);
    if (!str) return false;
    return r_read_nsstring(str, out, outLen) && out[0] != '\0';
}

// Bundle ID via SBApplicationIcon.application.bundleIdentifier (themer's
// known-stable path). Folders/widgets simply have none.
static bool cb_read_bundle_id(uint64_t icon, char *out, size_t outLen)
{
    if (out && outLen) out[0] = '\0';
    uint64_t app = cb_msg0_main(icon, "application");
    if (!app) return false;
    return cb_read_nsstring_sel(app, "bundleIdentifier", out, outLen);
}

// Average color of the icon image, computed locally from a PNG fetched
// from SpringBoard (apply-time only, badged icons only). False when the
// image is not loaded (off-screen) or anything in the chain is missing;
// the caller falls back to the manual/default color.
static bool cb_icon_average_color(uint64_t iconView,
                                  double *outR, double *outG, double *outB)
{
    uint64_t imageView = r_ivar_value(iconView, "_iconImageView");
    if (!r_is_objc_ptr(imageView)) {
        imageView = cb_msg0_main(iconView, "_iconImageView");
    }
    if (!imageView) return false;
    uint64_t image = cb_msg0_main(imageView, "image");
    if (!image) image = cb_msg0_main(imageView, "displayedImage");
    if (!image) return false;
    uint64_t uiImageCls = r_class("UIImage");
    if (r_is_objc_ptr(uiImageCls) &&
        !r_msg2_main(image, "isKindOfClass:", uiImageCls, 0, 0, 0)) {
        return false;
    }
    uint64_t png = r_dlsym_call(R_TIMEOUT, "UIImagePNGRepresentation",
                                image, 0, 0, 0, 0, 0, 0, 0);
    if (!r_is_objc_ptr(png)) return false;
    uint64_t retained = r_msg2_main(png, "retain", 0, 0, 0, 0);
    if (r_is_objc_ptr(retained)) png = retained;
    uint64_t length = r_msg2_main(png, "length", 0, 0, 0, 0);
    uint64_t bytes = r_msg2_main(png, "bytes", 0, 0, 0, 0);
    bool ok = false;
    if (length > 0 && length <= CB_PNG_CAP && bytes) {
        void *local = malloc((size_t)length);
        if (local && remote_read(bytes, local, length)) {
            NSData *data = [NSData dataWithBytes:local
                                          length:(NSUInteger)length];
            CGImageSourceRef source = CGImageSourceCreateWithData(
                (__bridge CFDataRef)data, NULL);
            CGImageRef cgImage = source
                ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
            if (source) CFRelease(source);
            if (cgImage) {
                uint8_t pixel[4] = {0, 0, 0, 0};
                CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
                CGContextRef context = CGBitmapContextCreate(
                    pixel, 1, 1, 8, 4, space,
                    kCGImageAlphaPremultipliedLast);
                if (context) {
                    CGContextDrawImage(context,
                                       CGRectMake(0, 0, 1, 1), cgImage);
                    CGContextRelease(context);
                    double alpha = pixel[3] / 255.0;
                    if (alpha > 0.05) {
                        *outR = cb_clamp01(pixel[0] / 255.0 / alpha, 0);
                        *outG = cb_clamp01(pixel[1] / 255.0 / alpha, 0);
                        *outB = cb_clamp01(pixel[2] / 255.0 / alpha, 0);
                        ok = true;
                    }
                }
                CGColorSpaceRelease(space);
                CGImageRelease(cgImage);
            }
        }
        free(local);
    }
    r_msg2_main(png, "release", 0, 0, 0, 0);
    return ok;
}

static NSString *cb_format_replacement(NSString *format, NSString *countText)
{
    if (format.length == 0) return countText;
    NSString *text = [format stringByReplacingOccurrencesOfString:@"{count}"
                                                       withString:countText];
    text = [text stringByReplacingOccurrencesOfString:@"%d"
                                           withString:countText];
    text = [text stringByReplacingOccurrencesOfString:@"%@"
                                           withString:countText];
    return text;
}

// ---------------------------------------------------------------------------
// Stop / apply
// ---------------------------------------------------------------------------

static bool cb_stop_locked(void)
{
    uint64_t owner = cb_state_owner();
    uint64_t state = owner ? cb_assoc_get(owner, "cyanideCozyBadgesState") : 0;
    if (!state) return true;

    uint64_t timer = cb_dict_get(state, "timer");
    if (r_is_objc_ptr(timer) && r_responds(timer, "invalidate")) {
        r_msg2_main(timer, "invalidate", 0, 0, 0, 0);
    }
    uint64_t observers = cb_dict_get(state, "observers");
    uint64_t centerCls = r_class("NSNotificationCenter");
    uint64_t center = r_is_objc_ptr(centerCls)
        ? cb_msg0_main(centerCls, "defaultCenter") : 0;
    if (r_is_objc_ptr(observers) && r_is_objc_ptr(center)) {
        uint64_t n = r_msg2_main(observers, "count", 0, 0, 0, 0);
        for (uint64_t i = 0; i < n && i < 64; i++) {
            uint64_t inv = r_msg2_main(observers, "objectAtIndex:", i,
                                       0, 0, 0);
            if (r_is_objc_ptr(inv)) {
                r_msg2_main(center, "removeObserver:", inv, 0, 0, 0);
            }
        }
    }
    // Remove pills and restore every saved alpha and the accessory
    // view's captured hidden state (complete restoration).
    uint64_t views = cb_dict_get(state, "views");
    uint64_t pills = cb_dict_get(state, "pills");
    uint64_t labelAlphas = cb_dict_get(state, "origLabelAlphas");
    uint64_t accessoryAlphas = cb_dict_get(state, "origAccessoryAlphas");
    uint64_t accessoryHidden = cb_dict_get(state, "origAccessoryHidden");
    if (r_is_objc_ptr(views)) {
        uint64_t n = r_msg2_main(views, "count", 0, 0, 0, 0);
        for (uint64_t i = 0; i < n && i < CB_VIEW_CAP; i++) {
            uint64_t view = r_msg2_main(views, "objectAtIndex:", i, 0, 0, 0);
            if (r_is_objc_ptr(pills) &&
                i < r_msg2_main(pills, "count", 0, 0, 0, 0)) {
                uint64_t pill = r_msg2_main(pills, "objectAtIndex:", i,
                                            0, 0, 0);
                if (r_is_objc_ptr(pill) &&
                    r_responds(pill, "removeFromSuperview")) {
                    r_msg2_main(pill, "removeFromSuperview", 0, 0, 0, 0);
                }
            }
            if (!r_is_objc_ptr(view)) continue;
            if (r_is_objc_ptr(labelAlphas) &&
                i < r_msg2_main(labelAlphas, "count", 0, 0, 0, 0) &&
                r_responds(view, "setIconLabelAlpha:")) {
                uint64_t saved = r_msg2_main(labelAlphas, "objectAtIndex:",
                                             i, 0, 0, 0);
                double alpha = cb_read_double(saved, "doubleValue", 1.0);
                r_msg2_main_raw(view, "setIconLabelAlpha:",
                                &alpha, sizeof(alpha),
                                NULL, 0, NULL, 0, NULL, 0);
            }
            if (r_is_objc_ptr(accessoryAlphas) &&
                i < r_msg2_main(accessoryAlphas, "count", 0, 0, 0, 0) &&
                r_responds(view, "setIconAccessoryAlpha:")) {
                uint64_t saved = r_msg2_main(accessoryAlphas,
                                             "objectAtIndex:", i, 0, 0, 0);
                double alpha = cb_read_double(saved, "doubleValue", 1.0);
                r_msg2_main_raw(view, "setIconAccessoryAlpha:",
                                &alpha, sizeof(alpha),
                                NULL, 0, NULL, 0, NULL, 0);
            }
            // Restore the accessory view's captured hidden state, never
            // a blanket unhide: an accessory that was already hidden at
            // apply (no badge, or the alpha path never hid it) must stay
            // hidden. -1 means no accessory existed at apply, so we hid
            // nothing and touch nothing; a state dictionary from before
            // this capture existed has no array and likewise leaves the
            // hidden flag to the SpringBoard refresh below.
            if (r_is_objc_ptr(accessoryHidden) &&
                i < r_msg2_main(accessoryHidden, "count", 0, 0, 0, 0)) {
                uint64_t saved = r_msg2_main(accessoryHidden,
                                             "objectAtIndex:", i, 0, 0, 0);
                double hidden = cb_read_double(saved, "doubleValue", -1.0);
                uint64_t accessory = cb_msg0_main(view, "accessoryView");
                if (hidden >= 0 && accessory &&
                    r_responds(accessory, "setHidden:")) {
                    r_msg2_main(accessory, "setHidden:",
                                hidden > 0.5 ? 1 : 0, 0, 0, 0);
                }
            }
            if (r_responds(view, "_updateAccessoryViewAnimated:")) {
                r_msg2_main(view, "_updateAccessoryViewAnimated:", 0, 0, 0, 0);
            }
            if (r_responds(view, "_updateLabel")) {
                r_msg2_main(view, "_updateLabel", 0, 0, 0, 0);
            }
        }
    }
    cb_assoc_set(owner, "cyanideCozyBadgesState", 0);
    return true;
}

bool cozybadges_stop_in_session(void)
{
    bool ok = cb_stop_locked();
    log_user("[COZYBADGES] stopped; badges and labels restored.\n");
    return ok;
}

void cozybadges_forget_remote_state(void)
{
    // State lives in SpringBoard; nothing app-side to forget.
}

bool cozybadges_apply_in_session(CozyBadgesConfig config)
{
    double cornerRadius = config.cornerRadius > 0 && isfinite(config.cornerRadius)
        ? config.cornerRadius : 9.0;
    if (cornerRadius > 20) cornerRadius = 20;
    double fontSize = config.fontSize > 0 && isfinite(config.fontSize)
        ? config.fontSize : 12.0;
    if (fontSize > 24) fontSize = 24;
    NSString *singular = config.singularText.length
        ? config.singularText : @"{count} notification";
    NSString *plural = config.pluralText.length
        ? config.pluralText : @"{count} notifications";

    static uint64_t views[CB_VIEW_CAP];
    static bool isDock[CB_VIEW_CAP];
    int viewCount = cb_collect_icon_views(config.enableDock, views, isDock,
                                          CB_VIEW_CAP);
    if (viewCount == 0) {
        log_user("[COZYBADGES] No icon views collected; nothing changed.\n");
        return false;
    }

    // Restore any previous install before capturing originals.
    cb_stop_locked();

    // State must be publishable before any pill is installed, or stop
    // could not restore later.
    if (!cb_state_owner() || !r_is_objc_ptr(r_class("NSMutableDictionary"))) {
        log_user("[COZYBADGES] State owner unavailable; nothing changed.\n");
        return false;
    }

    uint64_t labelCls = r_class("UILabel");
    uint64_t fontCls = r_class("UIFont");
    if (!r_is_objc_ptr(labelCls)) {
        log_user("[COZYBADGES] UILabel missing; nothing changed.\n");
        return false;
    }
    uint64_t fallbackFont = 0;
    if (r_is_objc_ptr(fontCls) &&
        r_responds(fontCls, "boldSystemFontOfSize:")) {
        fallbackFont = r_msg2_main_raw(fontCls, "boldSystemFontOfSize:",
                                       &fontSize, sizeof(fontSize),
                                       NULL, 0, NULL, 0, NULL, 0);
    }

    // Repair program: re-assert badge suppression, pill frame/z-order and
    // label alpha (SpringBoard relayouts and badge updates fight all
    // three; the frozen program is the SB-autonomous answer).
    uint64_t repairArray = cb_remote_array(NULL, 0);
    uint64_t invokeSel = r_sel("invoke");
    uint64_t repairInv = 0;
    if (r_is_objc_ptr(repairArray) && invokeSel) {
        CBArg arg = { &invokeSel, sizeof(invokeSel) };
        repairInv = cb_invocation(repairArray, "makeObjectsPerformSelector:",
                                  &arg, 1);
    }
    if (!r_is_objc_ptr(repairArray) || !r_is_objc_ptr(repairInv)) {
        log_user("[COZYBADGES] Could not build repair program; "
                 "nothing changed.\n");
        if (r_is_objc_ptr(repairArray)) {
            r_msg2_main(repairArray, "release", 0, 0, 0, 0);
        }
        return false;
    }

    uint64_t viewsArray = cb_remote_array(NULL, 0);
    uint64_t pillsArray = cb_remote_array(NULL, 0);
    uint64_t labelAlphasArray = cb_remote_array(NULL, 0);
    uint64_t accessoryAlphasArray = cb_remote_array(NULL, 0);
    uint64_t accessoryHiddenArray = cb_remote_array(NULL, 0);

    int installed = 0, badgedCount = 0, autoColorCount = 0, skipped = 0;
    for (int i = 0; i < viewCount; i++) {
        uint64_t view = views[i];
        CBRect bounds = {0, 0, 0, 0};
        if (!cb_read_rect(view, "bounds", &bounds) ||
            bounds.w <= 0 || bounds.h <= 0) {
            skipped++;
            continue;
        }
        // Widgets / stacks are much larger than app icons; their label
        // area is not a badge label. Leave them completely alone.
        if (bounds.w > 110 || bounds.h > 140) {
            skipped++;
            continue;
        }
        uint64_t icon = cb_msg0_main(view, "icon");
        if (!icon) {
            skipped++;
            continue;
        }
        int64_t badgeValue = r_responds(icon, "badgeValue")
            ? (int64_t)r_msg2_main(icon, "badgeValue", 0, 0, 0, 0) : 0;
        char badgeString[64] = {0};
        cb_read_nsstring_sel(view, "badgeString",
                             badgeString, sizeof(badgeString));
        if (!badgeString[0]) {
            // badgeNumberOrString may be NSNumber or NSString.
            uint64_t value = cb_msg0_main(icon, "badgeNumberOrString");
            if (value && !r_read_nsstring(value, badgeString,
                                          sizeof(badgeString))) {
                if (r_responds(value, "longLongValue")) {
                    int64_t n = (int64_t)r_msg2_main(value, "longLongValue",
                                                     0, 0, 0, 0);
                    if (n != 0) {
                        snprintf(badgeString, sizeof(badgeString),
                                 "%lld", (long long)n);
                        if (badgeValue == 0) badgeValue = n;
                    }
                }
            }
        }
        bool badged = badgeValue > 0 || badgeString[0] != '\0';
        char displayName[256] = {0};
        cb_read_nsstring_sel(icon, "displayName",
                             displayName, sizeof(displayName));
        if (!badged && !displayName[0]) {
            skipped++;
            continue;
        }

        double origLabelAlpha = cb_clamp01(
            cb_read_double(view, "iconLabelAlpha", 1.0), 1.0);
        double origAccessoryAlpha = cb_clamp01(
            cb_read_double(view, "iconAccessoryAlpha", 1.0), 1.0);
        // Captured before any suppression below (and after the previous
        // install was restored above), so stop can put the accessory
        // view's hidden flag back exactly. -1 = no accessory view (or
        // no isHidden) at apply: nothing of ours to undo for it.
        uint64_t origAccessory = cb_msg0_main(view, "accessoryView");
        double origAccessoryHidden = -1.0;
        if (origAccessory && r_responds(origAccessory, "isHidden")) {
            origAccessoryHidden =
                (r_msg2_main(origAccessory, "isHidden", 0, 0, 0, 0) & 0xff)
                    ? 1.0 : 0.0;
        }
        bool hideThisLabel = isDock[i] ? config.hideDockLabels
                                       : config.hideLabels;

        // Pill text.
        NSString *pillText = nil;
        if (badged && config.textReplacementEnabled) {
            NSString *countText = badgeValue > 0
                ? [NSString stringWithFormat:@"%lld", (long long)badgeValue]
                : [NSString stringWithUTF8String:badgeString];
            NSString *format = (badgeValue == 1 ||
                                strcmp(badgeString, "1") == 0)
                ? singular : plural;
            char bundleID[256] = {0};
            if (config.perAppText.count > 0 &&
                cb_read_bundle_id(icon, bundleID, sizeof(bundleID))) {
                NSArray<NSString *> *pair = [config.perAppText
                    objectForKey:[NSString stringWithUTF8String:bundleID]];
                if ([pair isKindOfClass:[NSArray class]] && pair.count > 0) {
                    NSString *override = (badgeValue == 1 ||
                                          strcmp(badgeString, "1") == 0)
                        ? pair.firstObject
                        : (pair.count > 1 ? [pair objectAtIndex:1] : nil);
                    if ([override isKindOfClass:[NSString class]] &&
                        override.length > 0) {
                        format = override;
                    }
                }
            }
            pillText = cb_format_replacement(format, countText);
        } else if (displayName[0]) {
            pillText = [NSString stringWithUTF8String:displayName];
        } else {
            pillText = [NSString stringWithUTF8String:badgeString];
        }

        // Pill colors. Auto color is fetched only for badged icons (the
        // only visible pills); unbadged pills stay hidden with the
        // manual/default colors until the next refresh.
        double autoR = 0, autoG = 0, autoB = 0;
        bool haveAuto = false;
        if (badged && ((config.backgroundEnabled &&
                        config.backgroundAutoColor) ||
                       (config.textColorEnabled && config.textAutoColor))) {
            haveAuto = cb_icon_average_color(view, &autoR, &autoG, &autoB);
            if (haveAuto) autoColorCount++;
        }
        double bgR = cb_clamp01(config.backgroundRed, 0.95);
        double bgG = cb_clamp01(config.backgroundGreen, 0.25);
        double bgB = cb_clamp01(config.backgroundBlue, 0.25);
        double bgA = cb_clamp01(config.backgroundAlpha, 0.92);
        if (config.backgroundAutoColor && haveAuto) {
            bgR = autoR; bgG = autoG; bgB = autoB;
        }
        double textR = cb_clamp01(config.textRed, 1.0);
        double textG = cb_clamp01(config.textGreen, 1.0);
        double textB = cb_clamp01(config.textBlue, 1.0);
        double textA = cb_clamp01(config.textAlpha, 1.0);
        if (config.textAutoColor && haveAuto) {
            if (config.backgroundEnabled && config.backgroundAutoColor) {
                // Same source color for bg and text would be invisible;
                // use the contrasting black/white instead.
                double luminance = 0.299 * bgR + 0.587 * bgG + 0.114 * bgB;
                textR = textG = textB = luminance > 0.6 ? 0.0 : 1.0;
            } else {
                textR = autoR; textG = autoG; textB = autoB;
            }
        }

        // Build the pill in the label area.
        uint64_t labelView = cb_msg0_main(view, "labelView");
        CBRect labelFrame = {0, 0, 0, 0};
        bool haveLabelFrame = labelView &&
            cb_read_rect(labelView, "frame", &labelFrame) &&
            labelFrame.w > 0 && labelFrame.h > 0;
        double pillHeight = haveLabelFrame ? labelFrame.h : 18.0;
        if (pillHeight < 16) pillHeight = 16;
        if (pillHeight > 22) pillHeight = 22;
        CBRect pillFrame = {0, 0, bounds.w, pillHeight};
        uint64_t pillAlloc = r_msg2_main(labelCls, "alloc", 0, 0, 0, 0);
        uint64_t pill = r_is_objc_ptr(pillAlloc)
            ? r_msg2_main_raw(pillAlloc, "initWithFrame:",
                              &pillFrame, sizeof(pillFrame),
                              NULL, 0, NULL, 0, NULL, 0)
            : 0;
        if (!r_is_objc_ptr(pill)) {
            skipped++;
            continue;
        }
        uint64_t textStr = r_nsstr_retained(pillText.UTF8String ?: "");
        if (r_is_objc_ptr(textStr)) {
            r_msg2_main(pill, "setText:", textStr, 0, 0, 0);
            // The stock label is alpha-hidden under a visible pill, so
            // the pill carries the same words for accessibility.
            if (r_responds(pill, "setAccessibilityLabel:")) {
                r_msg2_main(pill, "setAccessibilityLabel:", textStr,
                            0, 0, 0);
            }
            r_msg2(textStr, "release", 0, 0, 0, 0);
        }
        uint64_t font = cb_msg0_main(view, "displayedLabelFont");
        if (!font) font = cb_msg0_main(view, "labelFont");
        if (!font) font = fallbackFont;
        if (r_is_objc_ptr(font) && r_responds(pill, "setFont:")) {
            r_msg2_main(pill, "setFont:", font, 0, 0, 0);
        }
        r_msg2_main(pill, "setTextAlignment:", 1 /* center */, 0, 0, 0);
        r_msg2_main(pill, "setLineBreakMode:", 4 /* truncating tail */,
                    0, 0, 0);
        r_msg2_main(pill, "setAdjustsFontSizeToFitWidth:", 1, 0, 0, 0);
        double minScale = 0.7;
        r_msg2_main_raw(pill, "setMinimumScaleFactor:",
                        &minScale, sizeof(minScale),
                        NULL, 0, NULL, 0, NULL, 0);
        if (config.textColorEnabled) {
            uint64_t color = cb_color(textR, textG, textB, textA);
            if (r_is_objc_ptr(color)) {
                r_msg2_main(pill, "setTextColor:", color, 0, 0, 0);
            }
        }
        if (config.backgroundEnabled) {
            uint64_t color = cb_color(bgR, bgG, bgB, bgA);
            if (r_is_objc_ptr(color)) {
                r_msg2_main(pill, "setBackgroundColor:", color, 0, 0, 0);
            }
            uint64_t layer = cb_msg0_main(pill, "layer");
            if (layer) {
                r_msg2_main_raw(layer, "setCornerRadius:",
                                &cornerRadius, sizeof(cornerRadius),
                                NULL, 0, NULL, 0, NULL, 0);
                r_msg2_main(layer, "setMasksToBounds:", 1, 0, 0, 0);
            }
        }
        r_msg2_main(pill, "setUserInteractionEnabled:", 0, 0, 0, 0);
        // Flexible margins on all sides: the pill keeps its fitted size
        // and stays centred in the label area when the icon view is
        // resized between repair ticks (rotation, folder open/close).
        // UIViewAutoresizingFlexible{Left,Right,Top,Bottom}Margin.
        if (r_responds(pill, "setAutoresizingMask:")) {
            r_msg2_main(pill, "setAutoresizingMask:",
                        (1 | 4 | 8 | 32), 0, 0, 0);
        }
        // Size to text, pad, cap at the icon view width, center on the
        // label area (or the bottom of the icon view for the Dock).
        if (r_responds(pill, "sizeToFit")) {
            r_msg2_main(pill, "sizeToFit", 0, 0, 0, 0);
        }
        CBRect fitted = {0, 0, 0, 0};
        double pillWidth = bounds.w;
        if (cb_read_rect(pill, "frame", &fitted) && fitted.w > 0) {
            pillWidth = fitted.w + 12.0;
        }
        if (pillWidth > bounds.w - 2) pillWidth = bounds.w - 2;
        if (pillWidth < 24) pillWidth = 24;
        double centerX = haveLabelFrame
            ? labelFrame.x + labelFrame.w / 2.0 : bounds.w / 2.0;
        double pillY = haveLabelFrame
            ? labelFrame.y + (labelFrame.h - pillHeight) / 2.0
            : bounds.h - pillHeight - 1.0;
        pillFrame.x = centerX - pillWidth / 2.0;
        pillFrame.y = pillY;
        pillFrame.w = pillWidth;
        pillFrame.h = pillHeight;
        r_msg2_main_raw(pill, "setFrame:", &pillFrame, sizeof(pillFrame),
                        NULL, 0, NULL, 0, NULL, 0);
        r_msg2_main(pill, "setHidden:", badged ? 0 : 1, 0, 0, 0);
        r_msg2_main(view, "addSubview:", pill, 0, 0, 0);
        r_msg2_main(view, "bringSubviewToFront:", pill, 0, 0, 0);

        // Suppress the stock badge; the pill replaces it.
        bool accessoryAlphaOK = r_responds(view, "setIconAccessoryAlpha:");
        if (accessoryAlphaOK) {
            double zero = 0;
            r_msg2_main_raw(view, "setIconAccessoryAlpha:",
                            &zero, sizeof(zero),
                            NULL, 0, NULL, 0, NULL, 0);
        } else {
            uint64_t accessory = cb_msg0_main(view, "accessoryView");
            if (accessory && r_responds(accessory, "setHidden:")) {
                r_msg2_main(accessory, "setHidden:", 1, 0, 0, 0);
            }
        }
        // Stock label: hidden under a visible pill (no double text), and
        // hidden at rest when configured; otherwise untouched.
        double labelAlpha = badged ? 0 : (hideThisLabel ? 0 : origLabelAlpha);
        if (r_responds(view, "setIconLabelAlpha:")) {
            r_msg2_main_raw(view, "setIconLabelAlpha:",
                            &labelAlpha, sizeof(labelAlpha),
                            NULL, 0, NULL, 0, NULL, 0);
        }

        // Frozen repair entries for this icon.
        if (accessoryAlphaOK) {
            double zero = 0;
            CBArg arg = { &zero, sizeof(zero) };
            uint64_t inv = cb_invocation(view, "setIconAccessoryAlpha:",
                                         &arg, 1);
            if (r_is_objc_ptr(inv)) {
                cb_array_add(repairArray, inv);
                r_msg2_main(inv, "release", 0, 0, 0, 0);
            }
        }
        {
            CBArg arg = { &labelAlpha, sizeof(labelAlpha) };
            uint64_t inv = cb_invocation(view, "setIconLabelAlpha:",
                                         &arg, 1);
            if (r_is_objc_ptr(inv)) {
                cb_array_add(repairArray, inv);
                r_msg2_main(inv, "release", 0, 0, 0, 0);
            }
        }
        {
            CBArg arg = { &pill, sizeof(pill) };
            uint64_t inv = cb_invocation(view, "bringSubviewToFront:",
                                         &arg, 1);
            if (r_is_objc_ptr(inv)) {
                cb_array_add(repairArray, inv);
                r_msg2_main(inv, "release", 0, 0, 0, 0);
            }
        }
        {
            CBArg arg = { &pillFrame, sizeof(pillFrame) };
            uint64_t inv = cb_invocation(pill, "setFrame:", &arg, 1);
            if (r_is_objc_ptr(inv)) {
                cb_array_add(repairArray, inv);
                r_msg2_main(inv, "release", 0, 0, 0, 0);
            }
        }

        cb_array_add(viewsArray, view);
        cb_array_add(pillsArray, pill);
        cb_array_add(labelAlphasArray, cb_number_double(origLabelAlpha));
        cb_array_add(accessoryAlphasArray,
                     cb_number_double(origAccessoryAlpha));
        cb_array_add(accessoryHiddenArray,
                     cb_number_double(origAccessoryHidden));
        r_msg2_main(pill, "release", 0, 0, 0, 0);
        installed++;
        if (badged) badgedCount++;
    }

    if (installed == 0) {
        log_user("[COZYBADGES] No icon views could be installed; "
                 "nothing changed.\n");
        r_msg2_main(repairArray, "release", 0, 0, 0, 0);
        r_msg2_main(repairInv, "release", 0, 0, 0, 0);
        if (r_is_objc_ptr(viewsArray)) r_msg2_main(viewsArray, "release", 0, 0, 0, 0);
        if (r_is_objc_ptr(pillsArray)) r_msg2_main(pillsArray, "release", 0, 0, 0, 0);
        if (r_is_objc_ptr(labelAlphasArray)) r_msg2_main(labelAlphasArray, "release", 0, 0, 0, 0);
        if (r_is_objc_ptr(accessoryAlphasArray)) r_msg2_main(accessoryAlphasArray, "release", 0, 0, 0, 0);
        if (r_is_objc_ptr(accessoryHiddenArray)) r_msg2_main(accessoryHiddenArray, "release", 0, 0, 0, 0);
        return false;
    }

    // State dictionary (detach-proof stop / restore).
    uint64_t owner = cb_state_owner();
    uint64_t dictCls = r_class("NSMutableDictionary");
    uint64_t state = r_is_objc_ptr(dictCls)
        ? r_msg2_main(dictCls, "dictionary", 0, 0, 0, 0) : 0;
    if (!owner || !r_is_objc_ptr(state)) {
        // Pills are already installed; without state we cannot restore
        // later, so roll back through a temporary state instead of
        // leaving orphaned pills behind.
        printf("[COZYBADGES] diag: state publish failed owner=0x%llx "
               "state=0x%llx; rolling back\n",
               (unsigned long long)owner, (unsigned long long)state);
        if (owner && r_is_objc_ptr(viewsArray)) {
            uint64_t rollback = r_is_objc_ptr(dictCls)
                ? r_msg2_main(dictCls, "dictionary", 0, 0, 0, 0) : 0;
            if (r_is_objc_ptr(rollback)) {
                uint64_t retained = r_msg2_main(rollback, "retain",
                                                0, 0, 0, 0);
                if (r_is_objc_ptr(retained)) rollback = retained;
                cb_dict_set(rollback, "views", viewsArray);
                cb_dict_set(rollback, "pills", pillsArray);
                cb_dict_set(rollback, "origLabelAlphas", labelAlphasArray);
                cb_dict_set(rollback, "origAccessoryAlphas",
                            accessoryAlphasArray);
                cb_dict_set(rollback, "origAccessoryHidden",
                            accessoryHiddenArray);
                cb_assoc_set(owner, "cyanideCozyBadgesState", rollback);
                r_msg2_main(rollback, "release", 0, 0, 0, 0);
                cb_stop_locked();
            }
        }
        r_msg2_main(repairArray, "release", 0, 0, 0, 0);
        r_msg2_main(repairInv, "release", 0, 0, 0, 0);
        if (r_is_objc_ptr(viewsArray)) r_msg2_main(viewsArray, "release", 0, 0, 0, 0);
        if (r_is_objc_ptr(pillsArray)) r_msg2_main(pillsArray, "release", 0, 0, 0, 0);
        if (r_is_objc_ptr(labelAlphasArray)) r_msg2_main(labelAlphasArray, "release", 0, 0, 0, 0);
        if (r_is_objc_ptr(accessoryAlphasArray)) r_msg2_main(accessoryAlphasArray, "release", 0, 0, 0, 0);
        if (r_is_objc_ptr(accessoryHiddenArray)) r_msg2_main(accessoryHiddenArray, "release", 0, 0, 0, 0);
        return false;
    }
    {
        uint64_t retained = r_msg2_main(state, "retain", 0, 0, 0, 0);
        if (r_is_objc_ptr(retained)) state = retained;
    }
    uint64_t observers = cb_remote_array(NULL, 0);
    cb_dict_set(state, "views", viewsArray);
    cb_dict_set(state, "pills", pillsArray);
    cb_dict_set(state, "origLabelAlphas", labelAlphasArray);
    cb_dict_set(state, "origAccessoryAlphas", accessoryAlphasArray);
    cb_dict_set(state, "origAccessoryHidden", accessoryHiddenArray);
    cb_dict_set(state, "repairProgram", repairArray);
    cb_dict_set(state, "repairInv", repairInv);
    cb_dict_set(state, "observers", observers);

    uint64_t timer = 0;
    {
        uint64_t timerCls = r_class("NSTimer");
        if (r_is_objc_ptr(timerCls) &&
            r_responds(timerCls,
                       "scheduledTimerWithTimeInterval:invocation:repeats:")) {
            double interval = CB_REPAIR_INTERVAL;
            uint8_t repeats = 1;
            timer = r_msg2_main_raw(
                timerCls, "scheduledTimerWithTimeInterval:invocation:repeats:",
                &interval, sizeof(interval),
                &repairInv, sizeof(repairInv),
                &repeats, sizeof(repeats),
                NULL, 0);
            if (r_is_objc_ptr(timer) && r_responds(timer, "setTolerance:")) {
                double tolerance = 5.0;
                r_msg2_main_raw(timer, "setTolerance:",
                                &tolerance, sizeof(tolerance),
                                NULL, 0, NULL, 0, NULL, 0);
            }
        }
    }
    cb_dict_set(state, "timer", timer);

    {
        uint64_t centerCls = r_class("NSNotificationCenter");
        uint64_t center = r_is_objc_ptr(centerCls)
            ? cb_msg0_main(centerCls, "defaultCenter") : 0;
        const char *names[] = {
            "SBIconControllerIconBadgeVisibilityDidChangeNotification",
            "SBLockScreenUndimmedNotification",
        };
        if (r_is_objc_ptr(center)) {
            for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
                uint64_t name = r_nsstr_retained(names[i]);
                if (!r_is_objc_ptr(name)) continue;
                r_msg2_main(center, "addObserver:selector:name:object:",
                            repairInv, invokeSel, name, 0);
                r_msg2(name, "release", 0, 0, 0, 0);
            }
            cb_array_add(observers, repairInv);
        }
    }

    cb_assoc_set(owner, "cyanideCozyBadgesState", state);
    printf("[COZYBADGES] applied installed=%d badged=%d autoColor=%d "
           "skipped=%d timer=%d\n",
           installed, badgedCount, autoColorCount, skipped,
           r_is_objc_ptr(timer) ? 1 : 0);
    log_user("[COZYBADGES] CozyBadges active (%d icons, %d with badges).\n",
             installed, badgedCount);

    r_msg2_main(state, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(observers)) r_msg2_main(observers, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(viewsArray)) r_msg2_main(viewsArray, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(pillsArray)) r_msg2_main(pillsArray, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(labelAlphasArray)) r_msg2_main(labelAlphasArray, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(accessoryAlphasArray)) r_msg2_main(accessoryAlphasArray, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(accessoryHiddenArray)) r_msg2_main(accessoryHiddenArray, "release", 0, 0, 0, 0);
    r_msg2_main(repairArray, "release", 0, 0, 0, 0);
    r_msg2_main(repairInv, "release", 0, 0, 0, 0);
    return true;
}

bool cozybadges_refresh_in_session(CozyBadgesConfig config)
{
    return cozybadges_apply_in_session(config);
}
