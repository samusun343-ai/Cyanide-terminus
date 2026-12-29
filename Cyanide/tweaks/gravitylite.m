//
//  gravitylite.m
//  RemoteCall-only core port of Julio Verne's Gravity tweak.
//

#import "gravitylite.h"
#import "remote_objc.h"
#import "sb_walk.h"
#import "../TaskRop/RemoteCall.h"
#import "../LogTextView.h"

#import <Foundation/Foundation.h>
#import <math.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

typedef struct {
    double a;
    double b;
    double c;
    double d;
    double tx;
    double ty;
} GL_CGAffineTransform;

typedef struct {
    double x;
    double y;
    double w;
    double h;
} GL_CGRect;

typedef struct {
    double top;
    double left;
    double bottom;
    double right;
} GL_UIEdgeInsets;

static uint64_t s_gravity_ptrs[8];
static volatile int s_gravity_ptr_count = 0;
static const uint64_t kGravityLiteOverlayTag = 0x47524156ULL; // "GRAV"

static uint64_t gl_safe_msg(uint64_t obj, const char *selName,
                            uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3)
{
    if (!r_is_objc_ptr(obj) || !selName) return 0;
    if (!r_responds_main(obj, selName)) return 0;
    return r_msg2_main(obj, selName, a0, a1, a2, a3);
}

static uint64_t gl_icon_controller(void)
{
    // User log 2026-12-29: after a background safe-detach, every later
    // apply/stop failed with "SBIconController missing" (17 times),
    // leaving Gravity applied but unstoppable. The old form here was a
    // responds-guarded main-thread send; the form other 27-adapted
    // tweaks use (darksword_layout rc_icon_controller) is a plain
    // non-main r_msg sharedInstance. Try that first, then the guarded
    // main forms, with retries for a session that is still warming up,
    // and log which stage failed so the next log is decisive.
    for (int attempt = 0; attempt < 5; attempt++) {
        uint64_t cls = r_class("SBIconController");
        if (r_is_objc_ptr(cls)) {
            uint64_t ctrl = r_msg(cls, r_sel("sharedInstance"), 0, 0, 0, 0);
            if (r_is_objc_ptr(ctrl)) return ctrl;
            ctrl = gl_safe_msg(cls, "sharedInstance", 0, 0, 0, 0);
            if (r_is_objc_ptr(ctrl)) return ctrl;
            ctrl = gl_safe_msg(cls, "sharedInstanceIfExists", 0, 0, 0, 0);
            if (r_is_objc_ptr(ctrl)) return ctrl;
            if (attempt == 4) {
                printf("[GRAVITY] diag controller: class=0x%llx respondsShared=%d instance=nil\n",
                       (unsigned long long)cls,
                       r_responds(cls, "sharedInstance") ? 1 : 0);
            }
        } else if (attempt == 4) {
            printf("[GRAVITY] diag controller: SBIconController class lookup failed\n");
        }
        usleep(100000);
    }
    return 0;
}

static uint64_t gl_icon_manager(uint64_t ctrl)
{
    return gl_safe_msg(ctrl, "iconManager", 0, 0, 0, 0);
}

static uint64_t gl_root_folder_controller(uint64_t ctrl, uint64_t mgr);

static uint64_t gl_dock_list_view(uint64_t ctrl, uint64_t mgr)
{
    uint64_t dock = gl_safe_msg(mgr, "dockListView", 0, 0, 0, 0);
    if (!r_is_objc_ptr(dock)) dock = gl_safe_msg(ctrl, "dockListView", 0, 0, 0, 0);
    if (!r_is_objc_ptr(dock)) {
        uint64_t rootFC = gl_root_folder_controller(ctrl, mgr);
        dock = gl_safe_msg(rootFC, "dockListView", 0, 0, 0, 0);
    }
    return dock;
}

static uint64_t gl_current_root_list_view(uint64_t ctrl, uint64_t mgr);

static uint64_t gl_state_key(void)
{
    return r_sel("cyanideGravityLiteState");
}

static uint64_t gl_get_state(uint64_t ctrl)
{
    uint64_t key = gl_state_key();
    if (!r_is_objc_ptr(ctrl) || !key) return 0;
    return r_dlsym_call(R_TIMEOUT, "objc_getAssociatedObject",
                        ctrl, key, 0, 0, 0, 0, 0, 0);
}

static void gl_set_state(uint64_t ctrl, uint64_t state)
{
    uint64_t key = gl_state_key();
    if (!r_is_objc_ptr(ctrl) || !key) return;
    r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject",
                 ctrl, key, state, state ? 1 : 0, 0, 0, 0, 0);
}

static uint64_t gl_new_remote(const char *className)
{
    uint64_t cls = r_class(className);
    if (!r_is_objc_ptr(cls)) return 0;
    return r_msg2(cls, "new", 0, 0, 0, 0);
}

static void gl_release(uint64_t obj)
{
    if (r_is_objc_ptr(obj)) r_msg2(obj, "release", 0, 0, 0, 0);
}

static uint64_t gl_key(const char *s)
{
    return r_nsstr_retained(s);
}

static int gl_local_ios_major(void)
{
    // Same source the iOS 27 adapted tweaks use (darksword_layout et al.):
    // the local process version. It cannot fail the way a RemoteCall
    // round trip can, so path selection never silently falls into the
    // snapshot path on iOS 27 because a version read was lost.
    return (int)NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
}

static int gl_remote_ios_major(void)
{
    uint64_t uid = r_class("UIDevice");
    uint64_t device = r_is_objc_ptr(uid) ? r_msg2(uid, "currentDevice", 0, 0, 0, 0) : 0;
    uint64_t version = r_is_objc_ptr(device) ? gl_safe_msg(device, "systemVersion", 0, 0, 0, 0) : 0;
    char buf[32] = {0};
    if (!r_read_nsstring(version, buf, sizeof(buf))) return 0;
    int major = atoi(buf);
    return major > 0 ? major : 0;
}

static void gl_dict_set(uint64_t dict, const char *key, uint64_t value)
{
    if (!r_is_objc_ptr(dict) || !r_is_objc_ptr(value)) return;
    uint64_t k = gl_key(key);
    if (!r_is_objc_ptr(k)) return;
    r_msg2(dict, "setObject:forKey:", value, k, 0, 0);
    gl_release(k);
}

static uint64_t gl_dict_get(uint64_t dict, const char *key)
{
    if (!r_is_objc_ptr(dict)) return 0;
    uint64_t k = gl_key(key);
    if (!r_is_objc_ptr(k)) return 0;
    uint64_t value = r_msg2(dict, "objectForKey:", k, 0, 0, 0);
    gl_release(k);
    return value;
}

static void gl_array_add(uint64_t array, uint64_t obj)
{
    if (!r_is_objc_ptr(array) || !r_is_objc_ptr(obj)) return;
    r_msg2(array, "addObject:", obj, 0, 0, 0);
}

static uint64_t gl_array_count(uint64_t array)
{
    if (!r_is_objc_ptr(array)) return 0;
    return r_msg2(array, "count", 0, 0, 0, 0);
}

static uint64_t gl_array_object(uint64_t array, uint64_t index)
{
    if (!r_is_objc_ptr(array)) return 0;
    return r_msg2(array, "objectAtIndex:", index, 0, 0, 0);
}

static uint64_t gl_subviews(uint64_t view)
{
    return gl_safe_msg(view, "subviews", 0, 0, 0, 0);
}

static bool gl_ptr_seen(uint64_t ptr, const uint64_t *items, int count)
{
    for (int i = 0; i < count; i++) {
        if (items[i] == ptr) return true;
    }
    return false;
}

static void gl_set_double(uint64_t obj, const char *selName, double value)
{
    if (!r_is_objc_ptr(obj) || !r_responds_main(obj, selName)) return;
    r_msg2_main_raw(obj, selName,
                    &value, sizeof(value),
                    NULL, 0, NULL, 0, NULL, 0);
}

static void gl_set_bool(uint64_t obj, const char *selName, bool value)
{
    if (!r_is_objc_ptr(obj) || !r_responds_main(obj, selName)) return;
    uint8_t v = value ? 1 : 0;
    r_msg2_main_raw(obj, selName,
                    &v, sizeof(v),
                    NULL, 0, NULL, 0, NULL, 0);
}

static void gl_set_integer(uint64_t obj, const char *selName, uint64_t value)
{
    if (!r_is_objc_ptr(obj) || !r_responds_main(obj, selName)) return;
    r_msg2_main(obj, selName, value, 0, 0, 0);
}

static bool gl_get_double(uint64_t obj, const char *selName, double *out)
{
    if (!r_is_objc_ptr(obj) || !selName || !out || !r_responds_main(obj, selName)) return false;
    *out = 0.0;
    return r_msg2_main_struct_ret(obj, selName,
                                  out, sizeof(*out),
                                  NULL, 0, NULL, 0, NULL, 0, NULL, 0);
}

static uint64_t gl_number_with_double(double value)
{
    uint64_t cls = r_class("NSNumber");
    if (!r_is_objc_ptr(cls)) return 0;
    return r_msg2_main_raw(cls, "numberWithDouble:",
                           &value, sizeof(value),
                           NULL, 0, NULL, 0, NULL, 0);
}

static uint64_t gl_value_with_rect(GL_CGRect rect)
{
    uint64_t cls = r_class("NSValue");
    if (!r_is_objc_ptr(cls)) return 0;
    return r_msg2_main_raw(cls, "valueWithCGRect:",
                           &rect, sizeof(rect),
                           NULL, 0, NULL, 0, NULL, 0);
}

static bool gl_get_rect(uint64_t obj, const char *selName, GL_CGRect *out)
{
    if (!r_is_objc_ptr(obj) || !selName || !out || !r_responds_main(obj, selName)) return false;
    memset(out, 0, sizeof(*out));
    return r_msg2_main_struct_ret(obj, selName,
                                  out, sizeof(*out),
                                  NULL, 0, NULL, 0, NULL, 0, NULL, 0);
}

static void gl_set_rect(uint64_t obj, const char *selName, GL_CGRect rect)
{
    if (!r_is_objc_ptr(obj) || !selName || !r_responds_main(obj, selName)) return;
    r_msg2_main_raw(obj, selName,
                    &rect, sizeof(rect),
                    NULL, 0, NULL, 0, NULL, 0);
}

static bool gl_rect_from_value(uint64_t value, GL_CGRect *out)
{
    if (!r_is_objc_ptr(value) || !out) return false;
    memset(out, 0, sizeof(*out));
    return r_msg2_main_struct_ret(value, "CGRectValue",
                                  out, sizeof(*out),
                                  NULL, 0, NULL, 0, NULL, 0, NULL, 0);
}

static bool gl_rect_valid(GL_CGRect rect)
{
    return rect.w > 1.0 && rect.h > 1.0;
}

static GL_CGRect gl_rect_intersection(GL_CGRect a, GL_CGRect b)
{
    double x1 = fmax(a.x, b.x);
    double y1 = fmax(a.y, b.y);
    double x2 = fmin(a.x + a.w, b.x + b.w);
    double y2 = fmin(a.y + a.h, b.y + b.h);
    if (x2 <= x1 || y2 <= y1) return (GL_CGRect){0};
    return (GL_CGRect){x1, y1, x2 - x1, y2 - y1};
}

static bool gl_rect_overlaps_bounds(GL_CGRect rect, GL_CGRect bounds)
{
    double maxX = rect.x + rect.w;
    double maxY = rect.y + rect.h;
    return maxX > 1.0 &&
           maxY > 1.0 &&
           rect.x < bounds.w - 1.0 &&
           rect.y < bounds.h - 1.0;
}

static uint64_t gl_view_window(uint64_t view)
{
    return gl_safe_msg(view, "window", 0, 0, 0, 0);
}

static bool gl_convert_rect_to_view(uint64_t view,
                                    GL_CGRect rect,
                                    uint64_t targetView,
                                    GL_CGRect *out)
{
    if (!r_is_objc_ptr(view) || !out || !r_responds_main(view, "convertRect:toView:")) return false;
    uint64_t target = targetView;
    memset(out, 0, sizeof(*out));
    return r_msg2_main_struct_ret(view, "convertRect:toView:",
                                  out, sizeof(*out),
                                  &rect, sizeof(rect),
                                  &target, sizeof(target),
                                  NULL, 0, NULL, 0);
}

static bool gl_view_is_hidden(uint64_t view)
{
    if (!r_is_objc_ptr(view)) return true;
    if (r_responds_main(view, "isHidden") && (r_msg2_main(view, "isHidden", 0, 0, 0, 0) & 0xff)) return true;
    return false;
}

static bool gl_view_has_visible_window_rect(uint64_t view)
{
    uint64_t window = gl_view_window(view);
    if (!r_is_objc_ptr(window) || gl_view_is_hidden(view)) return false;

    GL_CGRect bounds;
    GL_CGRect windowBounds;
    GL_CGRect inWindow;
    if (!gl_get_rect(view, "bounds", &bounds) || !gl_rect_valid(bounds)) return false;
    if (!gl_get_rect(window, "bounds", &windowBounds) || !gl_rect_valid(windowBounds)) return false;
    if (!gl_convert_rect_to_view(view, bounds, window, &inWindow) || !gl_rect_valid(inWindow)) return false;

    double maxX = inWindow.x + inWindow.w;
    double maxY = inWindow.y + inWindow.h;
    return maxX > 1.0 &&
           maxY > 1.0 &&
           inWindow.x < windowBounds.w - 1.0 &&
           inWindow.y < windowBounds.h - 1.0;
}

static void gl_reset_transform(uint64_t view)
{
    if (!r_is_objc_ptr(view) || !r_responds_main(view, "setTransform:")) return;
    GL_CGAffineTransform t = { 1.0, 0.0, 0.0, 1.0, 0.0, 0.0 };
    r_msg2_main_raw(view, "setTransform:",
                    &t, sizeof(t),
                    NULL, 0, NULL, 0, NULL, 0);
}

static void gl_layout_list_view(uint64_t listView)
{
    if (!r_is_objc_ptr(listView)) return;

    if (r_responds_main(listView, "setIconsNeedLayout")) {
        r_msg2_main(listView, "setIconsNeedLayout", 0, 0, 0, 0);
    }
    // iOS 27.0.1 SBIconListView (SpringBoardHome, 24A446) has
    // -layoutIconsIfNeeded:(double) and -layoutIconsIfNeeded; the old
    // -layoutIconsIfNeeded:domino: selector is gone, so the previous
    // code always fell through to the generic UIView fallback.
    if (r_responds_main(listView, "layoutIconsIfNeeded:")) {
        double duration = 0.2;
        r_msg2_main_raw(listView, "layoutIconsIfNeeded:",
                        &duration, sizeof(duration),
                        NULL, 0, NULL, 0, NULL, 0);
    } else if (r_responds_main(listView, "layoutIconsIfNeeded")) {
        r_msg2_main(listView, "layoutIconsIfNeeded", 0, 0, 0, 0);
    } else {
        gl_safe_msg(listView, "setNeedsLayout", 0, 0, 0, 0);
        gl_safe_msg(listView, "layoutIfNeeded", 0, 0, 0, 0);
    }
}

static uint64_t gl_alloc_init_with_items(const char *className, uint64_t items)
{
    uint64_t cls = r_class(className);
    if (!r_is_objc_ptr(cls) || !r_is_objc_ptr(items)) return 0;
    uint64_t obj = r_msg2(cls, "alloc", 0, 0, 0, 0);
    if (!r_is_objc_ptr(obj)) return 0;
    uint64_t inited = r_msg2_main(obj, "initWithItems:", items, 0, 0, 0);
    if (!r_is_objc_ptr(inited)) { gl_release(obj); return 0; }
    return inited;
}

static uint64_t gl_animator_for_reference_view(uint64_t referenceView)
{
    uint64_t cls = r_class("UIDynamicAnimator");
    if (!r_is_objc_ptr(cls) || !r_is_objc_ptr(referenceView)) return 0;
    uint64_t obj = r_msg2(cls, "alloc", 0, 0, 0, 0);
    if (!r_is_objc_ptr(obj)) return 0;
    uint64_t inited = r_msg2_main(obj, "initWithReferenceView:", referenceView, 0, 0, 0);
    if (!r_is_objc_ptr(inited)) { gl_release(obj); return 0; }
    return inited;
}

static uint64_t gl_view_with_frame(GL_CGRect frame)
{
    uint64_t cls = r_class("UIView");
    if (!r_is_objc_ptr(cls) || !gl_rect_valid(frame)) return 0;
    uint64_t obj = r_msg2(cls, "alloc", 0, 0, 0, 0);
    if (!r_is_objc_ptr(obj)) return 0;
    uint64_t inited = r_msg2_main_raw(obj, "initWithFrame:",
                                      &frame, sizeof(frame),
                                      NULL, 0, NULL, 0, NULL, 0);
    if (!r_is_objc_ptr(inited)) { gl_release(obj); return 0; }
    return inited;
}

// Snapshot acquisition chain, in order:
//  1. snapshotViewAfterScreenUpdates:NO  (the iOS 18-25 proven form; the
//     caller runs layoutIfNeeded first so frames/contents are settled)
//  2. snapshotViewAfterScreenUpdates:YES (iOS 27 can refuse a
//     non-updating snapshot for a freshly laid out icon; upstream Lara
//     CHGravityLite retry, commit b0f06f8)
//  3. resizableSnapshotViewFromRect:afterScreenUpdates:withCapInsets:
//     with YES, then NO (different render path; zero cap insets because
//     the physics item is never resized)
// A candidate is accepted only if it is a real object with non-trivial
// bounds and is not hidden. If every form fails the caller aborts the
// whole group: a missing icon must never become a hole in a hidden
// Home Screen, and there is no live-view fallback.
static bool gl_snapshot_candidate_ok(uint64_t snapshot)
{
    if (!r_is_objc_ptr(snapshot)) return false;
    if (gl_view_is_hidden(snapshot)) return false;
    GL_CGRect bounds;
    if (!gl_get_rect(snapshot, "bounds", &bounds)) return false;
    return bounds.w > 1.0 && bounds.h > 1.0;
}

static uint64_t gl_snapshot_for_view(uint64_t view,
                                     GL_CGRect sourceBounds,
                                     GL_CGRect frame)
{
    if (!r_is_objc_ptr(view)) return 0;
    uint64_t snapshot = 0;
    for (int attempt = 0; attempt < 4 && !r_is_objc_ptr(snapshot); attempt++) {
        uint64_t candidate = 0;
        if (attempt < 2) {
            candidate = gl_safe_msg(view, "snapshotViewAfterScreenUpdates:",
                                    attempt == 1 ? 1 : 0, 0, 0, 0);
        } else if (r_responds_main(view, "resizableSnapshotViewFromRect:afterScreenUpdates:withCapInsets:")) {
            uint8_t updates = attempt == 2 ? 1 : 0;
            GL_UIEdgeInsets insets = {0};
            candidate = r_msg2_main_raw(view, "resizableSnapshotViewFromRect:afterScreenUpdates:withCapInsets:",
                                        &sourceBounds, sizeof(sourceBounds),
                                        &updates, sizeof(updates),
                                        &insets, sizeof(insets),
                                        NULL, 0);
        }
        if (gl_snapshot_candidate_ok(candidate)) {
            snapshot = candidate;
        } else if (r_is_objc_ptr(candidate)) {
            gl_release(candidate);
        }
    }
    if (!r_is_objc_ptr(snapshot)) return 0;
    gl_reset_transform(snapshot);
    gl_set_rect(snapshot, "setFrame:", frame);
    return snapshot;
}

static uint64_t gl_overlay_for_list_view(uint64_t listView, GL_CGRect *overlayFrameOut)
{
    uint64_t window = gl_view_window(listView);
    if (!r_is_objc_ptr(window)) return 0;

    GL_CGRect listBounds;
    GL_CGRect overlayFrame;
    GL_CGRect windowBounds;
    if (!gl_get_rect(listView, "bounds", &listBounds) || !gl_rect_valid(listBounds)) return 0;
    if (!gl_get_rect(window, "bounds", &windowBounds) || !gl_rect_valid(windowBounds)) return 0;
    if (!gl_convert_rect_to_view(listView, listBounds, window, &overlayFrame) ||
        !gl_rect_valid(overlayFrame)) {
        return 0;
    }

    GL_CGRect clippedFrame = gl_rect_intersection(overlayFrame, windowBounds);
    if (!gl_rect_valid(clippedFrame) || clippedFrame.w < overlayFrame.w * 0.5) {
        return 0;
    }
    overlayFrame = clippedFrame;

    uint64_t overlay = gl_view_with_frame(overlayFrame);
    if (!r_is_objc_ptr(overlay)) return 0;
    gl_set_integer(overlay, "setTag:", kGravityLiteOverlayTag);
    gl_set_bool(overlay, "setClipsToBounds:", true);
    gl_set_bool(overlay, "setUserInteractionEnabled:", false);
    r_msg2_main(window, "addSubview:", overlay, 0, 0, 0);
    if (overlayFrameOut) *overlayFrameOut = overlayFrame;
    return overlay;
}

static void gl_set_array_views_alpha(uint64_t views, double alpha)
{
    uint64_t count = gl_array_count(views);
    if (count > 256) count = 256;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t view = gl_array_object(views, i);
        if (r_is_objc_ptr(view)) gl_set_double(view, "setAlpha:", alpha);
    }
}

static int gl_unhide_icon_array(uint64_t icons)
{
    uint64_t count = gl_array_count(icons);
    if (count > 256) count = 256;

    int restored = 0;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t icon = gl_array_object(icons, i);
        if (!r_is_objc_ptr(icon)) continue;
        gl_set_bool(icon, "setHidden:", false);
        gl_reset_transform(icon);
        restored++;
    }
    return restored;
}

static int gl_restore_live_items(uint64_t items, uint64_t parents, uint64_t frames)
{
    uint64_t count = gl_array_count(items);
    uint64_t parentCount = gl_array_count(parents);
    uint64_t frameCount = gl_array_count(frames);
    if (count > parentCount) count = parentCount;
    if (count > frameCount) count = frameCount;
    if (count > 64) count = 64;

    int restored = 0;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t item = gl_array_object(items, i);
        uint64_t parent = gl_array_object(parents, i);
        uint64_t frameValue = gl_array_object(frames, i);
        GL_CGRect frame;
        if (!r_is_objc_ptr(item) ||
            !r_is_objc_ptr(parent) ||
            !gl_rect_from_value(frameValue, &frame) ||
            !gl_rect_valid(frame)) {
            continue;
        }

        r_msg2_main(parent, "addSubview:", item, 0, 0, 0);
        gl_set_rect(item, "setFrame:", frame);
        restored++;
    }
    return restored;
}

static int gl_cleanup_gravity_overlays_in_window(uint64_t window, uint64_t uiViewCls)
{
    (void)uiViewCls;
    uint64_t subviews = gl_subviews(window);
    uint64_t count = gl_array_count(subviews);
    if (count > 512) count = 512;

    uint64_t selTag = r_sel("tag");
    if (!selTag) return 0;

    int removed = 0;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t view = gl_array_object(subviews, i);
        if (!r_is_objc_ptr(view)) continue;

        if (r_msg(view, selTag, 0, 0, 0, 0) != kGravityLiteOverlayTag) continue;

        r_msg2_main(view, "removeFromSuperview", 0, 0, 0, 0);
        removed++;
    }
    return removed;
}

static int gl_cleanup_gravity_overlays_in_app_windows(void)
{
    uint64_t uiViewCls = r_class("UIView");
    uint64_t appCls = r_class("UIApplication");
    uint64_t app = r_is_objc_ptr(appCls) ? r_msg2_main(appCls, "sharedApplication", 0, 0, 0, 0) : 0;
    uint64_t windows = r_is_objc_ptr(app) ? gl_safe_msg(app, "windows", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(uiViewCls) || !r_is_objc_ptr(windows)) return 0;

    uint64_t count = gl_array_count(windows);
    if (count > 64) count = 64;

    int removed = 0;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t window = gl_array_object(windows, i);
        if (!r_is_objc_ptr(window)) continue;
        removed += gl_cleanup_gravity_overlays_in_window(window, uiViewCls);
    }
    return removed;
}

static void gl_remove_push_behaviors(uint64_t animator)
{
    if (!r_is_objc_ptr(animator)) return;
    uint64_t pushCls = r_class("UIPushBehavior");
    uint64_t behaviors = gl_safe_msg(animator, "behaviors", 0, 0, 0, 0);
    if (!r_is_objc_ptr(pushCls) || !r_is_objc_ptr(behaviors)) return;

    uint64_t copy = r_msg2(behaviors, "copy", 0, 0, 0, 0);
    uint64_t list = r_is_objc_ptr(copy) ? copy : behaviors;
    uint64_t count = gl_array_count(list);
    if (count > 256) count = 256;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t behavior = gl_array_object(list, i);
        if (!r_is_objc_ptr(behavior)) continue;
        if (!(r_msg2(behavior, "isKindOfClass:", pushCls, 0, 0, 0) & 0xff)) continue;
        r_msg2_main(animator, "removeBehavior:", behavior, 0, 0, 0);
    }
    if (copy) gl_release(copy);
}

static uint64_t gl_root_folder_controller(uint64_t ctrl, uint64_t mgr)
{
    uint64_t roots[] = { mgr, ctrl };
    const char *sels[] = {
        "rootFolderController",
        "_rootFolderController",
        "rootFolderViewController",
        NULL,
    };
    for (int i = 0; i < 2; i++) {
        uint64_t root = roots[i];
        if (!r_is_objc_ptr(root)) continue;
        for (int s = 0; sels[s]; s++) {
            uint64_t fc = gl_safe_msg(root, sels[s], 0, 0, 0, 0);
            if (r_is_objc_ptr(fc)) return fc;
        }
    }
    return 0;
}

static uint64_t gl_current_root_list_view(uint64_t ctrl, uint64_t mgr)
{
    uint64_t list = 0;
    // iOS 27.0.1: SBHIconManager (the iconManager) owns
    // -currentRootIconList / -dockListView / -hasOpenFolder /
    // -rootFolderController (SpringBoardHome 24A446 headers). The old
    // candidate list never asked the manager for currentRootIconList,
    // the one selector that actually exists there.
    if ((gl_safe_msg(mgr, "hasOpenFolder", 0, 0, 0, 0) & 0xff) ||
        (gl_safe_msg(ctrl, "hasOpenFolder", 0, 0, 0, 0) & 0xff)) {
        list = gl_safe_msg(mgr, "currentFolderIconList", 0, 0, 0, 0);
        if (!r_is_objc_ptr(list)) list = gl_safe_msg(ctrl, "currentFolderIconList", 0, 0, 0, 0);
        if (!r_is_objc_ptr(list)) list = gl_safe_msg(ctrl, "currentFolderIconListView", 0, 0, 0, 0);
        // iOS 27 successor: the open folder's list is reached through
        // -_currentFolderController (SBHIconManager/SBIconController)
        // -> SBFolderController.currentIconListView (both declared in
        // the 24A446 headers). Without this, applying Gravity with a
        // folder open fell through to the root list behind it.
        if (!r_is_objc_ptr(list)) {
            uint64_t folderFC = gl_safe_msg(mgr, "_currentFolderController", 0, 0, 0, 0);
            if (!r_is_objc_ptr(folderFC)) {
                folderFC = gl_safe_msg(ctrl, "_currentFolderController", 0, 0, 0, 0);
            }
            list = gl_safe_msg(folderFC, "currentIconListView", 0, 0, 0, 0);
        }
    }

    uint64_t rootFC = gl_root_folder_controller(ctrl, mgr);
    if (!r_is_objc_ptr(list)) list = gl_safe_msg(rootFC, "currentIconListView", 0, 0, 0, 0);
    if (!r_is_objc_ptr(list)) list = gl_safe_msg(rootFC, "currentRootIconListView", 0, 0, 0, 0);
    if (!r_is_objc_ptr(list)) list = gl_safe_msg(rootFC, "currentIconList", 0, 0, 0, 0);
    if (!r_is_objc_ptr(list)) list = gl_safe_msg(ctrl, "currentRootIconList", 0, 0, 0, 0);
    if (!r_is_objc_ptr(list)) list = gl_safe_msg(ctrl, "currentRootIconListView", 0, 0, 0, 0);
    if (!r_is_objc_ptr(list)) list = gl_safe_msg(ctrl, "currentIconListView", 0, 0, 0, 0);
    if (!r_is_objc_ptr(list)) list = gl_safe_msg(mgr, "currentRootIconList", 0, 0, 0, 0);
    if (!r_is_objc_ptr(list)) list = gl_safe_msg(mgr, "currentRootIconListView", 0, 0, 0, 0);
    if (!r_is_objc_ptr(list)) list = gl_safe_msg(mgr, "currentIconListView", 0, 0, 0, 0);
    return list;
}

static int gl_icon_views_from_list(uint64_t listView, uint64_t iconViewCls,
                                   uint64_t *out, int cap)
{
    (void)iconViewCls;
    int found = 0;

    const char *directSels[] = {"visibleIconViews", "iconViews", NULL};
    for (int s = 0; directSels[s]; s++) {
        if (!r_responds_main(listView, directSels[s])) continue;
        uint64_t arr = r_msg2_main(listView, directSels[s], 0, 0, 0, 0);
        if (!r_is_objc_ptr(arr)) continue;
        uint64_t n = r_msg2_main(arr, "count", 0, 0, 0, 0);
        if (n == 0 || n > 256) continue;
        for (uint64_t i = 0; i < n && found < cap; i++) {
            uint64_t icon = r_msg2_main(arr, "objectAtIndex:", i, 0, 0, 0);
            if (r_is_objc_ptr(icon) && !gl_ptr_seen(icon, out, found)) out[found++] = icon;
        }
    }

    const char *iconArraySels[] = {"visibleIcons", "icons", NULL};
    const char *viewForIconSels[] = {"displayedIconViewForIcon:", "iconViewForIcon:", "_iconViewForIcon:", NULL};
    for (int a = 0; iconArraySels[a]; a++) {
        if (!r_responds_main(listView, iconArraySels[a])) continue;
        uint64_t icons = r_msg2_main(listView, iconArraySels[a], 0, 0, 0, 0);
        if (!r_is_objc_ptr(icons)) continue;
        uint64_t n = r_msg2_main(icons, "count", 0, 0, 0, 0);
        if (n == 0 || n > 256) continue;

        for (int v = 0; viewForIconSels[v]; v++) {
            if (!r_responds_main(listView, viewForIconSels[v])) continue;
            for (uint64_t i = 0; i < n && found < cap; i++) {
                uint64_t icon = r_msg2_main(icons, "objectAtIndex:", i, 0, 0, 0);
                if (!r_is_objc_ptr(icon)) continue;
                uint64_t iconView = r_msg2_main(listView, viewForIconSels[v], icon, 0, 0, 0);
                if (r_is_objc_ptr(iconView) && !gl_ptr_seen(iconView, out, found)) out[found++] = iconView;
            }
        }
    }

    return found;
}


// One decisive log line per group, plus a sample icon frame re-read
// after ~250ms: if physics is ticking, the frame must move. This is
// what distinguishes "animator not running" from "layout snaps icons
// back" from "wrong list captured" in a user log.
static void gl_log_group_diag(const char *path, bool isDock,
                              uint64_t listView, uint64_t animator,
                              uint64_t gravity, uint64_t items,
                              int expected)
{
    GL_CGRect bounds = {0};
    gl_get_rect(listView, "bounds", &bounds);
    uint64_t window = gl_view_window(listView);
    double magnitude = -1, angle = -1;
    gl_get_double(gravity, "magnitude", &magnitude);
    gl_get_double(gravity, "angle", &angle);
    uint64_t behaviors = gl_array_count(gl_safe_msg(animator, "behaviors", 0, 0, 0, 0));
    int running = -1;
    if (r_responds_main(animator, "isRunning")) {
        running = (r_msg2_main(animator, "isRunning", 0, 0, 0, 0) & 0xff) ? 1 : 0;
    }
    uint64_t sample = gl_array_object(items, 0);
    GL_CGRect before = {0}, after = {0};
    if (r_is_objc_ptr(sample)) gl_get_rect(sample, "frame", &before);
    printf("[GRAVITY] diag %s %s: items=%llu/%d behaviors=%llu running=%d "
           "magnitude=%.2f angle=%.2f list=0x%llx bounds=%.0f,%.0f %.0fx%.0f window=0x%llx "
           "sampleFrame=%.0f,%.0f %.0fx%.0f\n",
           path, isDock ? "dock" : "home",
           (unsigned long long)gl_array_count(items), expected,
           (unsigned long long)behaviors, running, magnitude, angle,
           (unsigned long long)listView, bounds.x, bounds.y, bounds.w, bounds.h,
           (unsigned long long)window, before.x, before.y, before.w, before.h);
    usleep(250000);
    if (r_is_objc_ptr(sample)) gl_get_rect(sample, "frame", &after);
    int running2 = running;
    if (r_responds_main(animator, "isRunning")) {
        running2 = (r_msg2_main(animator, "isRunning", 0, 0, 0, 0) & 0xff) ? 1 : 0;
    }
    printf("[GRAVITY] diag %s %s +250ms: running=%d sampleFrame=%.0f,%.0f delta=%.1f,%.1f\n",
           path, isDock ? "dock" : "home", running2, after.x, after.y,
           after.x - before.x, after.y - before.y);
}

// Custom collision boundary (reference-view coordinates) replacing the
// reference bounds. The dock needs this: its list view is only ~84pt
// tall, so reference-bounds collision pins dock icons inside the dock
// strip where they can barely fall and pile up clipped -- the "dock
// looks wrong" symptom. Expanding the boundary upward lets dock icons
// bounce up into the home-screen area and settle back onto the dock
// floor, like the original Gravity. Returns true if installed.
static bool gl_add_custom_boundary(uint64_t collision, GL_CGRect boundaryRect)
{
    if (!gl_rect_valid(boundaryRect) ||
        !r_responds_main(collision, "addBoundaryWithIdentifier:forPath:")) {
        return false;
    }
    uint64_t pathCls = r_class("UIBezierPath");
    uint64_t path = 0;
    if (r_is_objc_ptr(pathCls) && r_responds_main(pathCls, "bezierPathWithRect:")) {
        path = r_msg2_main_raw(pathCls, "bezierPathWithRect:",
                               &boundaryRect, sizeof(boundaryRect),
                               NULL, 0, NULL, 0, NULL, 0);
    }
    uint64_t ident = gl_key("cyanideGravityBoundary");
    bool ok = false;
    if (r_is_objc_ptr(path) && r_is_objc_ptr(ident)) {
        r_msg2_main(collision, "addBoundaryWithIdentifier:forPath:",
                    ident, path, 0, 0);
        ok = true;
        printf("[GRAVITY] custom collision boundary %.0f,%.0f %.0fx%.0f\n",
               boundaryRect.x, boundaryRect.y, boundaryRect.w, boundaryRect.h);
    }
    if (ident) gl_release(ident);
    return ok;
}

// Snapshot group build: the safe fallback when the live in-place path
// (below) cannot be established. Still used on every iOS version.
//
// Why not move the live SBIconViews into the overlay (the old iOS 26/27
// "live icon" path)? SBIconListView owns those views: its layout engine
// repositions them on every layout pass, its icon-view map and drag/drop
// machinery assume they stay in the list, and UIDynamicAnimator writes
// center/transform on the same views. Reparenting them into a foreign
// overlay makes SpringBoard's layout and the animator fight over the
// same objects, which is how applying Gravity Lite scrambled the Home
// Screen (icons displaced/duplicated/missing, taps dead because the
// overlay is non-interactive, restore dependent on borrowed parent /
// frame pointers still being valid).
//
// Snapshots cannot corrupt the Home Screen: the real icon views are
// never reparented, reframed or transformed. The only mutations are
// (1) a tagged overlay added to the window, and (2) the list view's
// alpha, whose exact original value is stored in the group and put
// back on stop. If anything fails before the group is complete, the
// overlay is removed and alpha was never touched, so the Home Screen
// is exactly as it was.
static bool gl_build_group_snapshot(uint64_t groups,
                           uint64_t listView,
                           uint64_t iconViewCls,
                           GravityLiteConfig config,
                           bool isDock)
{
    enum { ICON_CAP = 256 };
    uint64_t itemViews[ICON_CAP] = {0};
    int iconCount = sb_collect_views_main(listView, iconViewCls, itemViews, ICON_CAP);
    if (iconCount <= 0) {
        // Fall back to the selector-candidate collection for list views
        // whose icon views are not plain subviews.
        uint32_t oldCollectSettle = r_settle_us(0);
        iconCount = gl_icon_views_from_list(listView, iconViewCls, itemViews, ICON_CAP);
        r_settle_us(oldCollectSettle);
    }
    if (iconCount <= 0) return false;

    double originalAlpha = 1.0;
    if (!gl_get_double(listView, "alpha", &originalAlpha)) return false;
    uint64_t originalAlphaNumber = gl_number_with_double(originalAlpha);
    if (!r_is_objc_ptr(originalAlphaNumber)) return false;

    GL_CGRect overlayFrame = {0};
    uint64_t overlay = gl_overlay_for_list_view(listView, &overlayFrame);
    if (!r_is_objc_ptr(overlay)) return false;

    uint64_t snapshots = gl_new_remote("NSMutableArray");
    uint64_t liveItems = gl_new_remote("NSMutableArray");
    uint64_t liveParents = gl_new_remote("NSMutableArray");
    uint64_t liveFrames = gl_new_remote("NSMutableArray");
    if (!r_is_objc_ptr(snapshots) ||
        !r_is_objc_ptr(liveItems) ||
        !r_is_objc_ptr(liveParents) ||
        !r_is_objc_ptr(liveFrames)) {
        r_msg2_main(overlay, "removeFromSuperview", 0, 0, 0, 0);
        gl_release(overlay);
        if (snapshots) gl_release(snapshots);
        if (liveItems) gl_release(liveItems);
        if (liveParents) gl_release(liveParents);
        if (liveFrames) gl_release(liveFrames);
        return false;
    }

    int added = 0;
    int expected = 0;
    bool captureFailed = false;
    // Settle pending layout once, before any snapshot: a snapshot taken
    // mid-layout is the known blank/refused case, and forcing
    // afterScreenUpdates:YES per icon would pay a render pass per icon.
    gl_safe_msg(listView, "layoutIfNeeded", 0, 0, 0, 0);
    uint32_t oldSettle = r_settle_us(0);
    GL_CGRect overlayBounds = {0.0, 0.0, overlayFrame.w, overlayFrame.h};
    for (int i = 0; i < iconCount; i++) {
        uint64_t icon = itemViews[i];
        if (!r_is_objc_ptr(icon) || gl_view_is_hidden(icon)) continue;

        GL_CGRect iconBounds;
        GL_CGRect iconInOverlay;
        if (!gl_get_rect(icon, "bounds", &iconBounds) || !gl_rect_valid(iconBounds)) continue;
        if (!gl_convert_rect_to_view(icon, iconBounds, overlay, &iconInOverlay) ||
            !gl_rect_valid(iconInOverlay)) continue;
        if (!gl_rect_overlaps_bounds(iconInOverlay, overlayBounds)) continue;

        expected++;
        // Widgets included: snapshot them like everything else. Moving a
        // live widget/icon view is exactly what this path exists to avoid.
        uint64_t snapshot = gl_snapshot_for_view(icon,
                                                 iconBounds,
                                                 iconInOverlay);
        if (!r_is_objc_ptr(snapshot)) {
            // A missing snapshot would leave a hole once the list is
            // hidden. Abort the whole group instead of applying a
            // partial Home Screen.
            captureFailed = true;
            break;
        }
        r_msg2_main(overlay, "addSubview:", snapshot, 0, 0, 0);
        gl_array_add(snapshots, snapshot);
        added++;
    }
    r_settle_us(oldSettle);

    if (captureFailed || added <= 0 || added != expected) {
        printf("[GRAVITY] snapshot capture incomplete for %s (%d/%d); not applying.\n",
               isDock ? "dock" : "home screen", added, expected);
        r_msg2_main(overlay, "removeFromSuperview", 0, 0, 0, 0);
        gl_release(overlay);
        gl_release(snapshots);
        gl_release(liveItems);
        gl_release(liveParents);
        gl_release(liveFrames);
        return false;
    }

    uint64_t animator = gl_animator_for_reference_view(overlay);
    if (!r_is_objc_ptr(animator)) {
        printf("[GRAVITY] Could not start physics for this icon group.\n");
        r_msg2_main(overlay, "removeFromSuperview", 0, 0, 0, 0);
        gl_release(overlay);
        gl_release(snapshots);
        gl_release(liveItems);
        gl_release(liveParents);
        gl_release(liveFrames);
        return false;
    }

    uint64_t collision = gl_alloc_init_with_items("UICollisionBehavior", snapshots);
    uint64_t itemBehavior = gl_alloc_init_with_items("UIDynamicItemBehavior", snapshots);
    uint64_t gravity = gl_alloc_init_with_items("UIGravityBehavior", snapshots);
    if (!r_is_objc_ptr(collision) || !r_is_objc_ptr(itemBehavior) ||
        !r_is_objc_ptr(gravity)) {
        printf("[GRAVITY] behavior creation failed (collision=%d item=%d gravity=%d); not applying.\n",
               r_is_objc_ptr(collision), r_is_objc_ptr(itemBehavior),
               r_is_objc_ptr(gravity));
        if (collision) gl_release(collision);
        if (itemBehavior) gl_release(itemBehavior);
        if (gravity) gl_release(gravity);
        r_msg2_main(overlay, "removeFromSuperview", 0, 0, 0, 0);
        gl_release(animator);
        gl_release(overlay);
        gl_release(snapshots);
        gl_release(liveItems);
        gl_release(liveParents);
        gl_release(liveFrames);
        return false;
    }
    GL_CGRect snapBoundary = isDock
        ? (GL_CGRect){overlayBounds.x, overlayBounds.y - 720.0,
                      overlayBounds.w, overlayBounds.h + 720.0}
        : (GL_CGRect){0, 0, 0, 0};
    if (isDock) gl_set_bool(overlay, "setClipsToBounds:", false);
    gl_set_bool(collision, "setTranslatesReferenceBoundsIntoBoundary:",
                !gl_add_custom_boundary(collision, snapBoundary));
    if (r_responds_main(collision, "setCollisionMode:")) {
        r_msg2_main(collision, "setCollisionMode:", 3, 0, 0, 0);
    }
    r_msg2_main(animator, "addBehavior:", collision, 0, 0, 0);

    gl_set_double(itemBehavior, "setElasticity:", config.bounce);
    gl_set_double(itemBehavior, "setFriction:", config.friction);
    gl_set_double(itemBehavior, "setDensity:", 1.0);
    gl_set_double(itemBehavior, "setResistance:", config.resistance);
    gl_set_double(itemBehavior, "setAngularResistance:", config.angularResistance);
    gl_set_bool(itemBehavior, "setAllowsRotation:", config.allowsRotation);
    r_msg2_main(animator, "addBehavior:", itemBehavior, 0, 0, 0);

    gl_set_double(gravity, "setAngle:", M_PI_2);
    gl_set_double(gravity, "setMagnitude:", config.magnitude);
    r_msg2_main(animator, "addBehavior:", gravity, 0, 0, 0);

    uint64_t behaviorCount = gl_array_count(gl_safe_msg(animator, "behaviors", 0, 0, 0, 0));
    if (behaviorCount < 3) {
        printf("[GRAVITY] animator has %llu behavior(s), expected 3; not applying.\n",
               (unsigned long long)behaviorCount);
        r_msg2_main(animator, "removeAllBehaviors", 0, 0, 0, 0);
        r_msg2_main(overlay, "removeFromSuperview", 0, 0, 0, 0);
        gl_release(collision);
        gl_release(itemBehavior);
        gl_release(gravity);
        gl_release(animator);
        gl_release(overlay);
        gl_release(snapshots);
        gl_release(liveItems);
        gl_release(liveParents);
        gl_release(liveFrames);
        return false;
    }

    uint64_t group = gl_new_remote("NSMutableDictionary");
    if (!r_is_objc_ptr(group)) {
        r_msg2_main(animator, "removeAllBehaviors", 0, 0, 0, 0);
        r_msg2_main(overlay, "removeFromSuperview", 0, 0, 0, 0);
        gl_release(collision);
        gl_release(itemBehavior);
        gl_release(gravity);
        gl_release(animator);
        gl_release(overlay);
        gl_release(snapshots);
        gl_release(liveItems);
        gl_release(liveParents);
        gl_release(liveFrames);
        return false;
    }
    gl_dict_set(group, "animator", animator);
    gl_dict_set(group, "gravity", gravity);
    gl_dict_set(group, "itemBehavior", itemBehavior);
    gl_dict_set(group, "collision", collision);
    gl_dict_set(group, "snapshots", snapshots);
    gl_dict_set(group, "liveItems", liveItems);
    gl_dict_set(group, "liveParents", liveParents);
    gl_dict_set(group, "liveFrames", liveFrames);
    gl_dict_set(group, "listView", listView);
    gl_dict_set(group, "overlay", overlay);
    gl_dict_set(group, "originalAlpha", originalAlphaNumber);
    gl_array_add(groups, group);
    gl_release(group);

    int n = __atomic_load_n(&s_gravity_ptr_count, __ATOMIC_RELAXED);
    if (n < 8) {
        s_gravity_ptrs[n] = gravity;
        __atomic_store_n(&s_gravity_ptr_count, n + 1, __ATOMIC_SEQ_CST);
    }

    // Hide the real list only now that the complete snapshot group is
    // installed and recorded for restore.
    gl_set_double(listView, "setAlpha:", 0.0);

    gl_log_group_diag("snapshot", isDock, listView, animator, gravity, snapshots, expected);
    printf("[GRAVITY] Captured %s snapshots: %d/%d item(s) (%.0f×%.0f pt), behaviors=%llu\n",
           isDock ? "dock" : "home screen",
           added, expected,
           overlayFrame.w, overlayFrame.h,
           (unsigned long long)behaviorCount);

    gl_release(collision);
    gl_release(itemBehavior);
    gl_release(gravity);
    gl_release(animator);
    gl_release(overlay);
    gl_release(snapshots);
    gl_release(liveItems);
    gl_release(liveParents);
    gl_release(liveFrames);
    return true;
}


// Live in-place group build: the real SBIconViews fall.
//
// Candidate evaluation (iOS 27.0.1, SpringBoardHome 24A446 class-dump):
//  A. In-place animator (chosen): icons stay subviews of their
//     SBIconListView; UIDynamicAnimator referenceView is that list
//     view. No reparenting, so _iconViews map, drag machinery and
//     model ownership are untouched. The old failure was reparenting
//     into a foreign overlay, not physics on the real views itself.
//  B. Layout suppression: SBIconListView has an official per-icon
//     mechanism, -pauseLayoutForIconView:forReason: returning an
//     assertion removed with -removePauseLayoutAssertion:, plus
//     -isLayoutPausedForIconView: to verify. That is used instead of
//     method_setImplementation on layoutIconsIfNeeded/layoutSubviews:
//     an IMP swap is class-wide (every page, folder and dock list),
//     breaks if SpringBoard calls the original through another entry
//     point, and cannot be scoped to the captured icons.
//     _layoutHidingAssertions / beginHidingIconsFromLayout: hide icons
//     from layout (drag placeholder semantics) -- wrong tool, it
//     would hide/compact the very icons that must fall.
//  C. Transform-only custom physics: rejected. It needs a per-frame
//     RemoteCall update loop from Cyanide (session must stay alive,
//     ~60 round trips/s/icon batch), while UIDynamicAnimator runs
//     entirely inside SpringBoard once installed.
//  D. Official remove/add (removeIconView:, _addIconViewsForIcons:):
//     rejected. Those mutate the list model/view map; restoring
//     exact order/state through them is strictly riskier than never
//     removing the views at all.
//
// Safety contract: every precondition is verified before physics
// starts (pause API present, list not in editing/jiggle mode, every
// captured icon is a direct subview with a valid frame, every pause
// assertion taken and read back via isLayoutPausedForIconView:,
// animator has all 3 behaviors). Any failure rolls back in reverse
// (behaviors off, frames/transforms restored, assertions removed,
// layout) and the caller falls back to the snapshot group. Stop does
// the same restore, so Deactivate/Restore returns the exact layout
// SpringBoard itself recomputes from its untouched model.
// boundaryRect: see gl_add_custom_boundary (dock upward expansion).
static bool gl_install_behaviors(uint64_t animator, uint64_t items,
                                 GravityLiteConfig config,
                                 GL_CGRect boundaryRect,
                                 uint64_t *collisionOut,
                                 uint64_t *itemBehaviorOut,
                                 uint64_t *gravityOut)
{
    uint64_t collision = gl_alloc_init_with_items("UICollisionBehavior", items);
    uint64_t itemBehavior = gl_alloc_init_with_items("UIDynamicItemBehavior", items);
    uint64_t gravity = gl_alloc_init_with_items("UIGravityBehavior", items);
    if (!r_is_objc_ptr(collision) || !r_is_objc_ptr(itemBehavior) ||
        !r_is_objc_ptr(gravity)) {
        printf("[GRAVITY] behavior creation failed (collision=%d item=%d gravity=%d); not applying.\n",
               r_is_objc_ptr(collision), r_is_objc_ptr(itemBehavior),
               r_is_objc_ptr(gravity));
        if (collision) gl_release(collision);
        if (itemBehavior) gl_release(itemBehavior);
        if (gravity) gl_release(gravity);
        return false;
    }
    gl_set_bool(collision, "setTranslatesReferenceBoundsIntoBoundary:",
                !gl_add_custom_boundary(collision, boundaryRect));
    if (r_responds_main(collision, "setCollisionMode:")) {
        r_msg2_main(collision, "setCollisionMode:", 3, 0, 0, 0); // Everything
    }
    r_msg2_main(animator, "addBehavior:", collision, 0, 0, 0);

    gl_set_double(itemBehavior, "setElasticity:", config.bounce);
    gl_set_double(itemBehavior, "setFriction:", config.friction);
    gl_set_double(itemBehavior, "setDensity:", 1.0);
    gl_set_double(itemBehavior, "setResistance:", config.resistance);
    gl_set_double(itemBehavior, "setAngularResistance:", config.angularResistance);
    gl_set_bool(itemBehavior, "setAllowsRotation:", config.allowsRotation);
    r_msg2_main(animator, "addBehavior:", itemBehavior, 0, 0, 0);

    gl_set_double(gravity, "setAngle:", M_PI_2);
    gl_set_double(gravity, "setMagnitude:", config.magnitude);
    r_msg2_main(animator, "addBehavior:", gravity, 0, 0, 0);

    uint64_t behaviorCount = gl_array_count(gl_safe_msg(animator, "behaviors", 0, 0, 0, 0));
    if (behaviorCount < 3) {
        printf("[GRAVITY] animator has %llu behavior(s), expected 3; not applying.\n",
               (unsigned long long)behaviorCount);
        r_msg2_main(animator, "removeAllBehaviors", 0, 0, 0, 0);
        gl_release(collision);
        gl_release(itemBehavior);
        gl_release(gravity);
        return false;
    }
    *collisionOut = collision;
    *itemBehaviorOut = itemBehavior;
    *gravityOut = gravity;
    return true;
}

static void gl_rollback_live_group(uint64_t listView, uint64_t animator,
                                   uint64_t icons, uint64_t frames,
                                   uint64_t assertions)
{
    if (r_is_objc_ptr(animator)) {
        r_msg2_main(animator, "removeAllBehaviors", 0, 0, 0, 0);
    }
    uint64_t n = gl_array_count(icons);
    if (n > 256) n = 256;
    for (uint64_t i = 0; i < n; i++) {
        uint64_t icon = gl_array_object(icons, i);
        if (!r_is_objc_ptr(icon)) continue;
        gl_reset_transform(icon);
        GL_CGRect frame;
        uint64_t frameValue = gl_array_object(frames, i);
        if (gl_rect_from_value(frameValue, &frame) && gl_rect_valid(frame)) {
            gl_set_rect(icon, "setFrame:", frame);
        }
    }
    uint64_t m = gl_array_count(assertions);
    if (m > 256) m = 256;
    for (uint64_t i = 0; i < m; i++) {
        uint64_t assertion = gl_array_object(assertions, i);
        if (r_is_objc_ptr(assertion)) {
            gl_safe_msg(listView, "removePauseLayoutAssertion:", assertion, 0, 0, 0);
        }
    }
    gl_layout_list_view(listView);
}

static bool gl_build_group_live(uint64_t groups,
                                uint64_t listView,
                                uint64_t iconViewCls,
                                GravityLiteConfig config,
                                bool isDock)
{
    if (!r_responds_main(listView, "pauseLayoutForIconView:forReason:") ||
        !r_responds_main(listView, "removePauseLayoutAssertion:") ||
        !r_responds_main(listView, "isLayoutPausedForIconView:")) {
        printf("[GRAVITY] live path: pause-layout API missing on %s; snapshot fallback.\n",
               isDock ? "dock" : "home screen");
        return false;
    }
    if (r_responds_main(listView, "isEditing") &&
        (r_msg2_main(listView, "isEditing", 0, 0, 0, 0) & 0xff)) {
        printf("[GRAVITY] live path: %s is in editing mode; snapshot fallback.\n",
               isDock ? "dock" : "home screen");
        return false;
    }

    enum { ICON_CAP = 256 };
    uint64_t itemViews[ICON_CAP] = {0};
    int iconCount = sb_collect_views_main(listView, iconViewCls, itemViews, ICON_CAP);
    if (iconCount <= 0) return false;

    GL_CGRect listBounds;
    if (!gl_get_rect(listView, "bounds", &listBounds) || !gl_rect_valid(listBounds)) {
        return false;
    }
    gl_safe_msg(listView, "layoutIfNeeded", 0, 0, 0, 0);

    uint64_t icons = gl_new_remote("NSMutableArray");
    uint64_t frames = gl_new_remote("NSMutableArray");
    uint64_t assertions = gl_new_remote("NSMutableArray");
    if (!r_is_objc_ptr(icons) || !r_is_objc_ptr(frames) || !r_is_objc_ptr(assertions)) {
        if (icons) gl_release(icons);
        if (frames) gl_release(frames);
        if (assertions) gl_release(assertions);
        return false;
    }

    int expected = 0;
    bool captureFailed = false;
    uint64_t reason = gl_key("Cyanide Gravity Lite");
    uint32_t oldSettle = r_settle_us(0);
    for (int i = 0; i < iconCount; i++) {
        uint64_t icon = itemViews[i];
        if (!r_is_objc_ptr(icon) || gl_view_is_hidden(icon)) continue;
        GL_CGRect frame;
        if (!gl_get_rect(icon, "frame", &frame) || !gl_rect_valid(frame)) continue;
        if (!gl_rect_overlaps_bounds(frame, listBounds)) continue;
        expected++;
        // Only direct subviews: anything nested belongs to a container
        // whose own layout we do not pause.
        uint64_t parent = gl_safe_msg(icon, "superview", 0, 0, 0, 0);
        uint64_t frameValue = gl_value_with_rect(frame);
        if (parent != listView || !r_is_objc_ptr(frameValue) || !r_is_objc_ptr(reason)) {
            captureFailed = true;
            if (frameValue) gl_release(frameValue);
            break;
        }
        uint64_t assertion = r_msg2_main(listView, "pauseLayoutForIconView:forReason:",
                                         icon, reason, 0, 0);
        bool paused = r_is_objc_ptr(assertion) &&
            (r_msg2_main(listView, "isLayoutPausedForIconView:", icon, 0, 0, 0) & 0xff);
        if (!paused) {
            captureFailed = true;
            gl_release(frameValue);
            if (r_is_objc_ptr(assertion)) {
                gl_safe_msg(listView, "removePauseLayoutAssertion:", assertion, 0, 0, 0);
            }
            break;
        }
        gl_array_add(icons, icon);
        gl_array_add(frames, frameValue);
        gl_array_add(assertions, assertion);
        gl_release(frameValue);
    }
    r_settle_us(oldSettle);
    if (reason) gl_release(reason);

    int added = (int)gl_array_count(icons);
    if (captureFailed || added <= 0 || added != expected) {
        printf("[GRAVITY] live capture incomplete for %s (%d/%d); snapshot fallback.\n",
               isDock ? "dock" : "home screen", added, expected);
        gl_rollback_live_group(listView, 0, icons, frames, assertions);
        gl_release(icons);
        gl_release(frames);
        gl_release(assertions);
        return false;
    }

    uint64_t animator = gl_animator_for_reference_view(listView);
    uint64_t collision = 0, itemBehavior = 0, gravity = 0;
    if (!r_is_objc_ptr(animator) ||
        !gl_install_behaviors(animator, icons, config,
                              isDock ? (GL_CGRect){listBounds.x, listBounds.y - 720.0,
                                                   listBounds.w, listBounds.h + 720.0}
                                     : (GL_CGRect){0, 0, 0, 0},
                              &collision, &itemBehavior, &gravity)) {
        printf("[GRAVITY] live physics install failed for %s; snapshot fallback.\n",
               isDock ? "dock" : "home screen");
        gl_rollback_live_group(listView, animator, icons, frames, assertions);
        if (animator) gl_release(animator);
        gl_release(icons);
        gl_release(frames);
        gl_release(assertions);
        return false;
    }

    uint64_t group = gl_new_remote("NSMutableDictionary");
    if (!r_is_objc_ptr(group)) {
        gl_rollback_live_group(listView, animator, icons, frames, assertions);
        gl_release(collision);
        gl_release(itemBehavior);
        gl_release(gravity);
        gl_release(animator);
        gl_release(icons);
        gl_release(frames);
        gl_release(assertions);
        return false;
    }
    // Reordering/drag while physics owns center/transform is the one
    // user gesture that fights the animator; disable it for the group
    // and restore the exact original value on stop. Taps still work:
    // the real icons stay interactive, as in the original Gravity.
    double originalAllowsReordering = 1.0;
    if (r_responds_main(listView, "allowsReordering")) {
        originalAllowsReordering =
            (r_msg2_main(listView, "allowsReordering", 0, 0, 0, 0) & 0xff) ? 1.0 : 0.0;
        gl_set_bool(listView, "setAllowsReordering:", false);
    }
    // Dock icons bouncing above the dock strip must not be clipped by
    // the dock list view (or its container). Save and clear clipsToBounds
    // on both; stop restores the exact originals.
    uint64_t clipViews = 0, clipValues = 0;
    if (isDock) {
        clipViews = gl_new_remote("NSMutableArray");
        clipValues = gl_new_remote("NSMutableArray");
        uint64_t chain[2] = { listView,
                              gl_safe_msg(listView, "superview", 0, 0, 0, 0) };
        for (int ci = 0; ci < 2; ci++) {
            uint64_t v = chain[ci];
            if (!r_is_objc_ptr(v) || !r_responds_main(v, "clipsToBounds")) continue;
            double was = (r_msg2_main(v, "clipsToBounds", 0, 0, 0, 0) & 0xff) ? 1.0 : 0.0;
            uint64_t num = gl_number_with_double(was);
            if (r_is_objc_ptr(clipViews) && r_is_objc_ptr(clipValues) &&
                r_is_objc_ptr(num)) {
                gl_array_add(clipViews, v);
                gl_array_add(clipValues, num);
                gl_set_bool(v, "setClipsToBounds:", false);
                printf("[GRAVITY] dock clipsToBounds cleared on 0x%llx (was %.0f)\n",
                       (unsigned long long)v, was);
            }
            if (num) gl_release(num);
        }
    }
    uint64_t mode = gl_number_with_double(1.0); // 1 = live in-place
    uint64_t reordering = gl_number_with_double(originalAllowsReordering);
    gl_dict_set(group, "animator", animator);
    gl_dict_set(group, "gravity", gravity);
    gl_dict_set(group, "itemBehavior", itemBehavior);
    gl_dict_set(group, "collision", collision);
    gl_dict_set(group, "icons", icons);
    gl_dict_set(group, "originalFrames", frames);
    gl_dict_set(group, "pauseAssertions", assertions);
    gl_dict_set(group, "listView", listView);
    if (mode) gl_dict_set(group, "mode", mode);
    if (reordering) gl_dict_set(group, "originalAllowsReordering", reordering);
    if (r_is_objc_ptr(clipViews)) gl_dict_set(group, "clipViews", clipViews);
    if (r_is_objc_ptr(clipValues)) gl_dict_set(group, "clipValues", clipValues);
    gl_array_add(groups, group);
    gl_release(group);
    if (mode) gl_release(mode);
    if (reordering) gl_release(reordering);
    if (clipViews) gl_release(clipViews);
    if (clipValues) gl_release(clipValues);

    int n = __atomic_load_n(&s_gravity_ptr_count, __ATOMIC_RELAXED);
    if (n < 8) {
        s_gravity_ptrs[n] = gravity;
        __atomic_store_n(&s_gravity_ptr_count, n + 1, __ATOMIC_SEQ_CST);
    }
    // Kick: make the animator adopt current item state explicitly.
    for (uint64_t i = 0; i < gl_array_count(icons); i++) {
        uint64_t icon = gl_array_object(icons, i);
        if (r_is_objc_ptr(icon)) {
            gl_safe_msg(animator, "updateItemUsingCurrentState:", icon, 0, 0, 0);
        }
    }
    gl_log_group_diag("in-place", isDock, listView, animator, gravity, icons, expected);
    printf("[GRAVITY] Live %s icons under physics: %d/%d item(s) (%.0f×%.0f pt)\n",
           isDock ? "dock" : "home screen", added, expected,
           listBounds.w, listBounds.h);
    gl_release(collision);
    gl_release(itemBehavior);
    gl_release(gravity);
    gl_release(animator);
    gl_release(icons);
    gl_release(frames);
    gl_release(assertions);
    return true;
}

static bool gl_build_group(uint64_t groups,
                           uint64_t listView,
                           uint64_t iconViewCls,
                           GravityLiteConfig config,
                           bool isDock)
{
    if (gl_build_group_live(groups, listView, iconViewCls, config, isDock)) {
        return true;
    }
    return gl_build_group_snapshot(groups, listView, iconViewCls, config, isDock);
}

bool gravitylite_stop_in_session(void)
{
    __atomic_store_n(&s_gravity_ptr_count, 0, __ATOMIC_SEQ_CST);
    memset(s_gravity_ptrs, 0, sizeof(s_gravity_ptrs));

    uint64_t ctrl = gl_icon_controller();
    if (!r_is_objc_ptr(ctrl)) {
        printf("[GRAVITY] stop: SBIconController missing\n");
        return false;
    }

    uint64_t state = gl_get_state(ctrl);
    if (!r_is_objc_ptr(state)) {
        int orphans = gl_cleanup_gravity_overlays_in_app_windows();
        if (orphans > 0)
            printf("[GRAVITY] stop: removed %d orphaned overlay(s).\n", orphans);
        return true;
    }

    uint64_t groups = gl_dict_get(state, "groups");
    uint64_t count = gl_array_count(groups);
    if (count > 64) count = 64;
    int restoredIcons = 0;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t group = gl_array_object(groups, i);
        uint64_t animator  = gl_dict_get(group, "animator");
        uint64_t icons     = gl_dict_get(group, "icons");
        uint64_t snapshots = gl_dict_get(group, "snapshots");
        uint64_t liveItems = gl_dict_get(group, "liveItems");
        uint64_t liveParents = gl_dict_get(group, "liveParents");
        uint64_t liveFrames = gl_dict_get(group, "liveFrames");
        uint64_t originalIcons = gl_dict_get(group, "originalIcons");
        uint64_t sources   = gl_dict_get(group, "sources");
        uint64_t pauseAssertions = gl_dict_get(group, "pauseAssertions");
        uint64_t originalFrames  = gl_dict_get(group, "originalFrames");
        uint64_t listView  = gl_dict_get(group, "listView");
        uint64_t overlay   = gl_dict_get(group, "overlay");

        if (r_is_objc_ptr(animator)) {
            r_msg2_main(animator, "removeAllBehaviors", 0, 0, 0, 0);
        }

        uint64_t resetItems = r_is_objc_ptr(icons) ? icons : snapshots;
        uint64_t n = gl_array_count(resetItems);
        if (n > 256) n = 256;
        for (uint64_t j = 0; j < n; j++) {
            uint64_t item = gl_array_object(resetItems, j);
            if (!r_is_objc_ptr(item)) continue;
            gl_reset_transform(item);
            restoredIcons++;
        }

        // Live in-place group: frames back, pause assertions removed,
        // reordering restored, then SpringBoard's own layout (below)
        // recomputes the exact original arrangement from its model.
        if (r_is_objc_ptr(pauseAssertions) && r_is_objc_ptr(listView)) {
            uint64_t fn = gl_array_count(icons);
            if (fn > 256) fn = 256;
            for (uint64_t j = 0; j < fn; j++) {
                uint64_t item = gl_array_object(icons, j);
                GL_CGRect frame;
                if (r_is_objc_ptr(item) &&
                    gl_rect_from_value(gl_array_object(originalFrames, j), &frame) &&
                    gl_rect_valid(frame)) {
                    gl_set_rect(item, "setFrame:", frame);
                }
            }
            uint64_t an = gl_array_count(pauseAssertions);
            if (an > 256) an = 256;
            for (uint64_t j = 0; j < an; j++) {
                uint64_t assertion = gl_array_object(pauseAssertions, j);
                if (r_is_objc_ptr(assertion)) {
                    gl_safe_msg(listView, "removePauseLayoutAssertion:",
                                assertion, 0, 0, 0);
                }
            }
            uint64_t reordering = gl_dict_get(group, "originalAllowsReordering");
            if (r_is_objc_ptr(reordering)) {
                double stored = 1.0;
                if (gl_get_double(reordering, "doubleValue", &stored)) {
                    gl_set_bool(listView, "setAllowsReordering:", stored > 0.5);
                }
            }
            uint64_t clipViews = gl_dict_get(group, "clipViews");
            uint64_t clipValues = gl_dict_get(group, "clipValues");
            uint64_t cn = gl_array_count(clipViews);
            if (cn > 8) cn = 8;
            for (uint64_t j = 0; j < cn; j++) {
                uint64_t v = gl_array_object(clipViews, j);
                double stored = 0.0;
                if (r_is_objc_ptr(v) &&
                    gl_get_double(gl_array_object(clipValues, j),
                                  "doubleValue", &stored)) {
                    gl_set_bool(v, "setClipsToBounds:", stored > 0.5);
                }
            }
        }
        gl_restore_live_items(liveItems, liveParents, liveFrames);
        restoredIcons += gl_unhide_icon_array(originalIcons);
        gl_set_array_views_alpha(sources, 1.0);
        if (r_is_objc_ptr(listView)) {
            // Only snapshot groups hid the list; live groups never
            // touched alpha and must not have it forced to 1.
            uint64_t alphaNumber = gl_dict_get(group, "originalAlpha");
            if (r_is_objc_ptr(alphaNumber)) {
                double stored = 1.0;
                if (gl_get_double(alphaNumber, "doubleValue", &stored)) {
                    gl_set_double(listView, "setAlpha:", stored);
                }
            }
            gl_layout_list_view(listView);
        }

        if (r_is_objc_ptr(overlay)) {
            r_msg2_main(overlay, "removeFromSuperview", 0, 0, 0, 0);
        }
    }
    gl_set_state(ctrl, 0);
    int orphans = gl_cleanup_gravity_overlays_in_app_windows();
    if (orphans > 0)
        printf("[GRAVITY] Cleaned up %d orphaned overlay(s) and restored %d icons.\n", orphans, restoredIcons);
    else
        printf("[GRAVITY] Restored %d icons to the home screen.\n", restoredIcons);
    return true;
}

bool gravitylite_apply_in_session(GravityLiteConfig config)
{
    if (!(config.magnitude > 0.0)) config.magnitude = 1.0;
    if (!(config.bounce >= 0.0)) config.bounce = 0.0;
    if (config.bounce > 1.0) config.bounce = 1.0;
    if (!(config.friction >= 0.0)) config.friction = 0.0;
    if (config.friction > 1.0) config.friction = 1.0;
    if (!(config.resistance >= 0.0)) config.resistance = 0.0;
    if (!(config.angularResistance >= 0.0)) config.angularResistance = 0.0;
    if (!(config.explosionForce > 0.0)) config.explosionForce = 1.0;

    uint64_t ctrl = gl_icon_controller();
    if (!r_is_objc_ptr(ctrl)) {
        printf("[GRAVITY] SBIconController missing\n");
        return false;
    }
    (void)gravitylite_stop_in_session();
    __atomic_store_n(&s_gravity_ptr_count, 0, __ATOMIC_SEQ_CST);
    memset(s_gravity_ptrs, 0, sizeof(s_gravity_ptrs));

    uint64_t iconViewCls = r_class("SBIconView");
    uint64_t listViewCls = r_class("SBIconListView");
    if (!r_is_objc_ptr(iconViewCls) || !r_is_objc_ptr(listViewCls)) {
        printf("[GRAVITY] SpringBoard icon classes not found.\n");
        return false;
    }
    int iosMajor = gl_local_ios_major();
    if (iosMajor <= 0) iosMajor = gl_remote_ios_major();
    // Live in-place physics first (real icons fall, layout paused per
    // icon), snapshot overlay as the safe fallback. The old iOS 26/27
    // path reparented live icons into a foreign overlay, which is
    // what scrambled the Home Screen; see gl_build_group_live.
    printf("[GRAVITY] Using iOS %d live in-place path (snapshot fallback).\n",
           iosMajor > 0 ? iosMajor : 0);
    printf("[GRAVITY] build=in-place-v2 (22b5851+) path=live-in-place-first\n");
    printf("[GRAVITY] Resolving SpringBoard icon lists...\n");

    uint64_t mgr = gl_icon_manager(ctrl);

    uint64_t state = gl_new_remote("NSMutableDictionary");
    uint64_t groups = gl_new_remote("NSMutableArray");
    if (!r_is_objc_ptr(state) || !r_is_objc_ptr(groups)) {
        if (state) gl_release(state);
        if (groups) gl_release(groups);
        printf("[GRAVITY] state allocation failed\n");
        return false;
    }

    uint64_t dockListView = gl_dock_list_view(ctrl, mgr);

    // Home candidates, most specific first: the controller's current
    // root/folder list, then every visible SBIconListView in the
    // windows (excluding the dock), then the root folder controller's
    // lists. A candidate is only used if a complete snapshot group
    // builds from it; a failed candidate leaves nothing behind.
    enum { LV_CAP = 64 };
    uint64_t candidates[LV_CAP] = {0};
    int candidateCount = 0;
    uint64_t direct = gl_current_root_list_view(ctrl, mgr);
    if (r_is_objc_ptr(direct)) candidates[candidateCount++] = direct;

    uint64_t windowLists[LV_CAP] = {0};
    int windowCount = sb_collect_views_in_windows_main(listViewCls, windowLists, LV_CAP);
    if (windowCount <= 0) {
        uint64_t rootFC = gl_root_folder_controller(ctrl, mgr);
        uint64_t rootView = gl_safe_msg(rootFC, "rootFolderView", 0, 0, 0, 0);
        if (!r_is_objc_ptr(rootView)) rootView = gl_safe_msg(rootFC, "view", 0, 0, 0, 0);
        if (r_is_objc_ptr(rootView)) {
            windowCount = sb_collect_views_main(rootView, listViewCls, windowLists, LV_CAP);
        }
    }
    for (int i = 0; i < windowCount && candidateCount < LV_CAP; i++) {
        uint64_t listView = windowLists[i];
        if (!r_is_objc_ptr(listView)) continue;
        if (dockListView && listView == dockListView) continue;
        if (gl_ptr_seen(listView, candidates, candidateCount)) continue;
        if (!gl_view_has_visible_window_rect(listView)) continue;
        candidates[candidateCount++] = listView;
    }

    // Capture-count diagnosis: 8 home items in the 2026-12-29 user log
    // could be a widget-heavy page or a capture miss. Log every
    // candidate with its visible-rect state and icon-view count, and
    // do not let a non-visible direct candidate win over a visible
    // page list.
    for (int i = 0; i < candidateCount; i++) {
        uint64_t probe[256] = {0};
        int n = sb_collect_views_main(candidates[i], iconViewCls, probe, 256);
        printf("[GRAVITY] diag candidate %d/%d list=0x%llx visibleRect=%d iconViews=%d%s\n",
               i + 1, candidateCount, (unsigned long long)candidates[i],
               gl_view_has_visible_window_rect(candidates[i]) ? 1 : 0, n,
               candidates[i] == direct ? " (direct)" : "");
    }
    if (candidateCount > 1 && r_is_objc_ptr(direct) &&
        !gl_view_has_visible_window_rect(direct)) {
        for (int i = 1; i < candidateCount; i++) candidates[i - 1] = candidates[i];
        candidates[candidateCount - 1] = direct;
        printf("[GRAVITY] diag direct candidate not visible; visible pages first\n");
    }

    bool homeBuilt = false;
    uint64_t homeListView = 0;
    for (int attempt = 0; attempt < 12 && !homeBuilt; attempt++) {
        for (int i = 0; i < candidateCount && !homeBuilt; i++) {
            if (gl_build_group(groups, candidates[i], iconViewCls, config, false)) {
                homeBuilt = true;
                homeListView = candidates[i];
            }
        }
        if (!homeBuilt && attempt == 0)
            printf("[GRAVITY] Waiting for home screen icon list/window...\n");
        if (!homeBuilt) usleep(100000);
    }

    if (!homeBuilt) {
        printf("[GRAVITY] Home screen icon list could not be captured from %d candidate(s); not applying.\n",
               candidateCount);
        gl_release(groups);
        gl_release(state);
        return false;
    }

    bool dockBuilt = false;
    if (config.includeDock) {
        if (!r_is_objc_ptr(dockListView) || dockListView == homeListView ||
            !gl_build_group(groups, dockListView, iconViewCls, config, true)) {
            // Dock was requested: do not leave a half-applied tweak.
            // Roll the home group back through the normal stop path.
            printf("[GRAVITY] Dock icons could not be captured; rolling back.\n");
            gl_dict_set(state, "groups", groups);
            gl_set_state(ctrl, state);
            gl_release(groups);
            gl_release(state);
            (void)gravitylite_stop_in_session();
            return false;
        }
        dockBuilt = true;
    }

    printf("[GRAVITY] Installing physics behaviors in SpringBoard...\n");
    gl_dict_set(state, "groups", groups);
    gl_set_state(ctrl, state);
    printf("[GRAVITY] Physics started — magnitude=%.1fx, bounce=%.2f, friction=%.2f%s\n",
           config.magnitude, config.bounce, config.friction,
           dockBuilt ? ", dock included" : "");
    printf("[WARN] TO STOP GRAVITY: USE APP SWITCHER TO RETURN TO CYANIDE AND DEACTIVATE.\n");

    gl_release(groups);
    gl_release(state);
    return true;
}

bool gravitylite_explosion_in_session(double force)
{
    if (!(force > 0.0)) force = 1.0;

    uint64_t ctrl = gl_icon_controller();
    uint64_t state = r_is_objc_ptr(ctrl) ? gl_get_state(ctrl) : 0;
    if (!r_is_objc_ptr(state)) return false;

    uint64_t pushCls = r_class("UIPushBehavior");
    if (!r_is_objc_ptr(pushCls)) return false;

    uint64_t groups = gl_dict_get(state, "groups");
    uint64_t count = gl_array_count(groups);
    if (count > 64) count = 64;

    int pulses = 0;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t group = gl_array_object(groups, i);
        uint64_t animator  = gl_dict_get(group, "animator");
        uint64_t snapshots = gl_dict_get(group, "icons");
        if (!r_is_objc_ptr(snapshots)) snapshots = gl_dict_get(group, "snapshots");
        if (!r_is_objc_ptr(animator) || !r_is_objc_ptr(snapshots)) continue;

        gl_remove_push_behaviors(animator);

        uint64_t obj = r_msg2(pushCls, "alloc", 0, 0, 0, 0);
        uint64_t push = r_is_objc_ptr(obj)
            ? r_msg2_main(obj, "initWithItems:mode:", snapshots, 1, 0, 0)
            : 0;
        if (!r_is_objc_ptr(push)) continue;

        double angle = ((double)arc4random_uniform(62832) / 10000.0);
        gl_set_double(push, "setAngle:", angle);
        gl_set_double(push, "setMagnitude:", force);
        r_msg2_main(animator, "addBehavior:", push, 0, 0, 0);
        gl_set_bool(push, "setActive:", true);
        gl_release(push);
        pulses++;
    }

    if (pulses > 0)
        printf("[GRAVITY] Shake pulse applied to %d group(s).\n", pulses);
    return pulses > 0;
}

// Rebuild the local gravity-behavior pointer cache from the state
// dictionary kept in SpringBoard. Screen lock forgets the local cache
// (gravitylite_forget_remote_state) while the physics keeps running in
// SpringBoard; without this the tilt feed stayed dead after unlock
// until the next full re-apply.
static int gl_reacquire_gravity_ptrs(void)
{
    uint64_t ctrl = gl_icon_controller();
    uint64_t state = r_is_objc_ptr(ctrl) ? gl_get_state(ctrl) : 0;
    if (!r_is_objc_ptr(state)) return 0;
    uint64_t groups = gl_dict_get(state, "groups");
    uint64_t count = gl_array_count(groups);
    if (count > 8) count = 8;
    int found = 0;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t group = gl_array_object(groups, i);
        uint64_t gravity = gl_dict_get(group, "gravity");
        if (!r_is_objc_ptr(gravity)) continue;
        if (!r_responds_main(gravity, "setAngle:")) continue;
        s_gravity_ptrs[found++] = gravity;
    }
    __atomic_store_n(&s_gravity_ptr_count, found, __ATOMIC_SEQ_CST);
    if (found > 0)
        printf("[GRAVITY] tilt feed reacquired %d gravity behavior(s).\n", found);
    return found;
}

bool gravitylite_update_gravity_angle_in_session(double angle, double magnitude)
{
    if (!(angle == angle) || !(magnitude == magnitude)) return false;
    // A dead/zero motion feed must not switch gravity off: keep the
    // magnitude installed at apply time instead.
    if (magnitude < 0.1) return false;
    int count = __atomic_load_n(&s_gravity_ptr_count, __ATOMIC_SEQ_CST);
    if (count <= 0) count = gl_reacquire_gravity_ptrs();
    if (count <= 0) return false;
    uint32_t oldSettle = r_settle_us(0);
    for (int i = 0; i < count; i++) {
        uint64_t gb = s_gravity_ptrs[i];
        if (!r_is_objc_ptr(gb)) continue;
        gl_set_double(gb, "setAngle:", angle);
        gl_set_double(gb, "setMagnitude:", magnitude);
    }
    r_settle_us(oldSettle);
    return true;
}

void gravitylite_forget_remote_state(void)
{
    __atomic_store_n(&s_gravity_ptr_count, 0, __ATOMIC_SEQ_CST);
    memset(s_gravity_ptrs, 0, sizeof(s_gravity_ptrs));
}
