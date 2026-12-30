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
#import <time.h>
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
// Activate/Deactivate/Restore repeat tolerance is judged from these
// counters in the diag log (one test run must show every cycle).
static int s_apply_count = 0;
static int s_stop_count = 0;
// Set when the watchdog restored for editing/jiggle and owes a
// re-apply once editing ends.
static bool s_pending_reapply = false;
static int s_pending_attempts = 0;
// Set when apply deliberately left the Dock untouched because its
// group could not be made safe. The watchdog / slider update must
// not treat the missing dock group as a composition change and
// re-apply in a loop trying to add it back.
static bool s_dock_omitted = false;

static double gl_now_seconds(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}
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

// Single-attempt controller lookup for the watchdog/pulse paths: the
// retrying form above can stall the motion queue for ~0.5s when
// SpringBoard is unreachable, which the tilt/shake feed must not pay.
static uint64_t gl_icon_controller_quick(void)
{
    uint64_t cls = r_class("SBIconController");
    if (!r_is_objc_ptr(cls)) return 0;
    uint64_t ctrl = r_msg(cls, r_sel("sharedInstance"), 0, 0, 0, 0);
    if (r_is_objc_ptr(ctrl)) return ctrl;
    return gl_safe_msg(cls, "sharedInstanceIfExists", 0, 0, 0, 0);
}

static bool gl_get_bool(uint64_t obj, const char *selName)
{
    if (!r_is_objc_ptr(obj) || !r_responds_main(obj, selName)) return false;
    return (r_msg2_main(obj, selName, 0, 0, 0, 0) & 0xff) != 0;
}

// Class name for diag: one device log must show WHICH list was captured
// (root page vs folder vs App Library pod vs stack configuration).
static void gl_class_name(uint64_t obj, char *out, size_t outLen)
{
    if (outLen) out[0] = 0;
    if (!r_is_objc_ptr(obj)) return;
    uint64_t cls = r_msg2_main(obj, "class", 0, 0, 0, 0);
    if (!r_is_objc_ptr(cls)) return;
    uint64_t name = r_dlsym_call(R_TIMEOUT, "NSStringFromClass",
                                 cls, 0, 0, 0, 0, 0, 0, 0);
    if (r_is_objc_ptr(name)) r_read_nsstring(name, out, outLen);
}

static bool gl_is_kind(uint64_t obj, const char *className)
{
    uint64_t cls = r_class(className);
    if (!r_is_objc_ptr(obj) || !r_is_objc_ptr(cls)) return false;
    return (r_msg2_main(obj, "isKindOfClass:", cls, 0, 0, 0) & 0xff) != 0;
}

// App Library pod lists and the widget-stack configuration list are
// SBIconListView subclasses (24A446 headers:
// SBHLibraryCategoryPodIconListView, _SBHLibraryPodIconListView,
// SBHStackConfigurationIconListView). Gravity must never capture them:
// their icons live at mini context scale, and physics there is the
// measured App Library picture (full-size icons overlapping in pods,
// pods displaced). Simulation: sweep/gravity-sim.py S3/S4/S9.
static bool gl_list_is_library_or_stack(uint64_t listView)
{
    return gl_is_kind(listView, "SBHLibraryCategoryPodIconListView") ||
           gl_is_kind(listView, "_SBHLibraryPodIconListView") ||
           gl_is_kind(listView, "SBHStackConfigurationIconListView");
}

// App Library / Today overlay presented? SBHIconManager declares
// isMainDisplayLibraryViewVisible and isOverlayTodayOrLibraryViewVisible
// in 24A446. While either is up, the captured home list is occluded and
// its icon views may be purged/reused under a live animator; the old
// watchdog could not see this (desired list stays the home page).
static bool gl_library_or_today_visible(uint64_t mgr)
{
    return gl_get_bool(mgr, "isMainDisplayLibraryViewVisible") ||
           gl_get_bool(mgr, "isOverlayTodayOrLibraryViewVisible");
}

// Widget classification on iOS 27.0.1 (SpringBoardHome 24A446):
// a widget/stack on the Home Screen is an SBWidgetIcon model
// (SBWidgetIcon : SBLeafIcon) shown by a plain SBIconView
// (SBIconView.icon, SBIcon -isWidgetIcon / -isWidgetStackIcon).
// There is no separate widget view class to capture: the widget's
// SBIconView is a direct SBIconListView subview like any icon, so
// live in-place physics already covers widgets when they are
// classified and counted instead of treated as anonymous icons.
static bool gl_icon_view_is_widget(uint64_t iconView)
{
    uint64_t icon = gl_safe_msg(iconView, "icon", 0, 0, 0, 0);
    if (!r_is_objc_ptr(icon)) return false;
    return gl_get_bool(icon, "isWidgetIcon") ||
           gl_get_bool(icon, "isWidgetStackIcon");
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

// --- Dynamic-item geometry contract (2026-12-30 vphone measurement) ---
// UIDynamicAnimator owns an item's center and transform: on every tick
// it writes a rotation-only transform, discarding any scale the view
// carried, and it collides using the item's bounds size. SBIconView
// (27.0.1 SpringBoardHome) is not a plain view: it overrides setBounds:,
// carries iconContentScale / a scaling container, and its rendered
// size need not equal its bounds size. Handing such a view to the
// animator when frame size != bounds size or transform scale != 1
// therefore enlarges the rendered icon (scale discarded), makes
// neighbouring items overlap at t=0, and the collision solver ejects
// some of them (the measured picture: enlarged icons piled at the
// bottom, rotated folders stuck in the top-right corner, Dock icons
// ejected out of the dock strip entirely). Live items are therefore
// admitted only with identity-scale geometry; anything else falls
// back to the snapshot group, whose plain views are normalized to
// bounds == frame with an identity transform before physics starts.
static bool gl_get_transform(uint64_t view, GL_CGAffineTransform *out)
{
    if (!r_is_objc_ptr(view) || !out ||
        !r_responds_main(view, "transform")) return false;
    memset(out, 0, sizeof(*out));
    return r_msg2_main_struct_ret(view, "transform",
                                  out, sizeof(*out),
                                  NULL, 0, NULL, 0, NULL, 0, NULL, 0);
}

static void gl_set_transform(uint64_t view, GL_CGAffineTransform t)
{
    if (!r_is_objc_ptr(view) || !r_responds_main(view, "setTransform:")) return;
    r_msg2_main_raw(view, "setTransform:",
                    &t, sizeof(t),
                    NULL, 0, NULL, 0, NULL, 0);
}

static double gl_transform_scale(GL_CGAffineTransform t)
{
    return hypot(t.a, t.b);
}

// True only when the animator can own this view without changing its
// rendered size: bounds size == frame size, bounds origin ~0, and a
// pure identity transform (no scale, rotation or shear to discard).
static bool gl_geometry_is_animator_safe(GL_CGRect frame, GL_CGRect bounds,
                                         GL_CGAffineTransform t)
{
    return fabs(bounds.w - frame.w) <= 1.5 &&
           fabs(bounds.h - frame.h) <= 1.5 &&
           fabs(bounds.x) <= 1.5 && fabs(bounds.y) <= 1.5 &&
           fabs(t.a - 1.0) <= 0.02 && fabs(t.d - 1.0) <= 0.02 &&
           fabs(t.b) <= 0.02 && fabs(t.c) <= 0.02;
}

static bool gl_rects_overlap(GL_CGRect a, GL_CGRect b)
{
    double w = fmin(a.x + a.w, b.x + b.w) - fmax(a.x, b.x);
    double h = fmin(a.y + a.h, b.y + b.h) - fmax(a.y, b.y);
    return w > 4.0 && h > 4.0;
}

// Original transforms are stored as a flat NSNumber array (6 per
// item) so stop/rollback can put back the exact transform the icon
// had, instead of assuming identity (an identity reset on a scaled
// icon is itself an enlargement that only layout would repair).
static void gl_array_add_transform(uint64_t array, GL_CGAffineTransform t)
{
    double v[6] = { t.a, t.b, t.c, t.d, t.tx, t.ty };
    for (int i = 0; i < 6; i++) {
        uint64_t num = gl_number_with_double(v[i]);
        if (r_is_objc_ptr(num)) {
            gl_array_add(array, num);
            gl_release(num);
        }
    }
}

static bool gl_transform_from_array(uint64_t array, uint64_t index,
                                    GL_CGAffineTransform *out)
{
    if (!r_is_objc_ptr(array) || !out) return false;
    if (gl_array_count(array) < (index + 1) * 6) return false;
    double v[6];
    for (int i = 0; i < 6; i++) {
        if (!gl_get_double(gl_array_object(array, index * 6 + i),
                           "doubleValue", &v[i])) return false;
    }
    *out = (GL_CGAffineTransform){ v[0], v[1], v[2], v[3], v[4], v[5] };
    return true;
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
    // Normalize to the animator contract (see gl_geometry_is_animator_
    // safe): identity transform, bounds size == frame size, origin 0,
    // center at the frame center. A snapshot taken from a scaled
    // SBIconView can carry bounds larger than its rendered frame;
    // setFrame: alone leaves that mismatch for the animator to turn
    // into an enlarged, overlapping item. Verify by reading back and
    // refuse the candidate if the geometry did not take.
    gl_reset_transform(snapshot);
    GL_CGRect unitBounds = { 0.0, 0.0, frame.w, frame.h };
    gl_set_rect(snapshot, "setBounds:", unitBounds);
    if (r_responds_main(snapshot, "setCenter:")) {
        double center[2] = { frame.x + frame.w / 2.0,
                             frame.y + frame.h / 2.0 };
        r_msg2_main_raw(snapshot, "setCenter:",
                        center, sizeof(center),
                        NULL, 0, NULL, 0, NULL, 0);
    }
    GL_CGRect gotFrame = {0}, gotBounds = {0};
    GL_CGAffineTransform gotTransform = {0};
    bool ok = gl_get_rect(snapshot, "frame", &gotFrame) &&
              gl_get_rect(snapshot, "bounds", &gotBounds) &&
              gl_get_transform(snapshot, &gotTransform) &&
              gl_geometry_is_animator_safe(gotFrame, gotBounds,
                                           gotTransform) &&
              fabs(gotFrame.w - frame.w) <= 1.5 &&
              fabs(gotFrame.h - frame.h) <= 1.5 &&
              fabs(gotFrame.x - frame.x) <= 1.5 &&
              fabs(gotFrame.y - frame.y) <= 1.5;
    if (!ok) {
        printf("[GRAVITY] diag snapshot geometry refused: want %.0f,%.0f %.0fx%.0f got frame %.0f,%.0f %.0fx%.0f bounds %.0f,%.0f %.0fx%.0f scale=%.3f\n",
               frame.x, frame.y, frame.w, frame.h,
               gotFrame.x, gotFrame.y, gotFrame.w, gotFrame.h,
               gotBounds.x, gotBounds.y, gotBounds.w, gotBounds.h,
               gl_transform_scale(gotTransform));
        gl_release(snapshot);
        return 0;
    }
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
        gl_reset_transform(item);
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
    GL_CGRect before = {0}, after = {0}, sampleBounds = {0};
    GL_CGAffineTransform sampleTransform = {0};
    double sampleContentScale = -1;
    if (r_is_objc_ptr(sample)) {
        gl_get_rect(sample, "frame", &before);
        gl_get_rect(sample, "bounds", &sampleBounds);
        gl_get_transform(sample, &sampleTransform);
        gl_get_double(sample, "iconContentScale", &sampleContentScale);
    }
    printf("[GRAVITY] diag %s %s: items=%llu/%d behaviors=%llu running=%d "
           "magnitude=%.2f angle=%.2f list=0x%llx bounds=%.0f,%.0f %.0fx%.0f window=0x%llx "
           "sampleFrame=%.0f,%.0f %.0fx%.0f sampleBounds=%.0f,%.0f %.0fx%.0f sampleScale=%.3f iconContentScale=%.3f\n",
           path, isDock ? "dock" : "home",
           (unsigned long long)gl_array_count(items), expected,
           (unsigned long long)behaviors, running, magnitude, angle,
           (unsigned long long)listView, bounds.x, bounds.y, bounds.w, bounds.h,
           (unsigned long long)window, before.x, before.y, before.w, before.h,
           sampleBounds.x, sampleBounds.y, sampleBounds.w, sampleBounds.h,
           gl_transform_scale(sampleTransform), sampleContentScale);
    usleep(250000);
    if (r_is_objc_ptr(sample)) gl_get_rect(sample, "frame", &after);
    int running2 = running;
    if (r_responds_main(animator, "isRunning")) {
        running2 = (r_msg2_main(animator, "isRunning", 0, 0, 0, 0) & 0xff) ? 1 : 0;
    }
    printf("[GRAVITY] diag %s %s +250ms: running=%d sampleFrame=%.0f,%.0f %.0fx%.0f delta=%.1f,%.1f sizeDelta=%.1f,%.1f\n",
           path, isDock ? "dock" : "home", running2, after.x, after.y,
           after.w, after.h, after.x - before.x, after.y - before.y,
           after.w - before.w, after.h - before.h);
}

// Post-install verification, run after the diag settle (~250ms of
// physics): every item must still have its captured size and its
// center must still be inside (or within one item size of) the
// reference bounds. An enlarged item or an ejected center means the
// animator/geometry contract failed on this group; the caller rolls
// the group back instead of leaving a scrambled Home Screen behind.
static bool gl_verify_group_geometry(const char *path, bool isDock,
                                     uint64_t items,
                                     const GL_CGRect *originalFrames,
                                     int itemCount,
                                     GL_CGRect referenceBounds)
{
    for (int i = 0; i < itemCount; i++) {
        uint64_t item = gl_array_object(items, (uint64_t)i);
        if (!r_is_objc_ptr(item)) continue;
        GL_CGRect frame = {0};
        if (!gl_get_rect(item, "frame", &frame) || !gl_rect_valid(frame)) {
            printf("[GRAVITY] diag verify %s %s item %d: frame unreadable; rolling back group\n",
                   path, isDock ? "dock" : "home", i);
            return false;
        }
        double cx = frame.x + frame.w / 2.0;
        double cy = frame.y + frame.h / 2.0;
        bool sizeOK = fabs(frame.w - originalFrames[i].w) <= 2.0 &&
                      fabs(frame.h - originalFrames[i].h) <= 2.0;
        bool centerOK =
            cx >= referenceBounds.x - frame.w &&
            cx <= referenceBounds.x + referenceBounds.w + frame.w &&
            cy >= referenceBounds.y - frame.h &&
            cy <= referenceBounds.y + referenceBounds.h + frame.h;
        if (!sizeOK || !centerOK) {
            printf("[GRAVITY] diag verify %s %s item %d: frame %.0f,%.0f %.0fx%.0f original %.0fx%.0f sizeOK=%d centerOK=%d; rolling back group\n",
                   path, isDock ? "dock" : "home", i,
                   frame.x, frame.y, frame.w, frame.h,
                   originalFrames[i].w, originalFrames[i].h,
                   sizeOK ? 1 : 0, centerOK ? 1 : 0);
            return false;
        }
    }
    return true;
}

// Custom collision boundary (reference-view coordinates) replacing the
// reference bounds. DISABLED 2026-12-30: the dock upward expansion
// (720pt) plus clipsToBounds clearing is what let ejected Dock icons
// leave the dock strip and vanish (empty dock background in the
// vphone measurement) while only two ancestor levels were unclipped.
// Until item geometry is proven by the diag/verify logs on device,
// both groups use reference-bounds collision and the Dock stays a
// normal dock: icons fall and settle inside the strip. Re-enabling
// the expansion needs the geometry logs plus a full ancestor clip
// audit, not just the list view and its superview.
__attribute__((unused))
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
static bool gl_install_behaviors(uint64_t animator, uint64_t items,
                                 uint64_t plainItems,
                                 uint64_t widgetItems,
                                 GravityLiteConfig config,
                                 GL_CGRect boundaryRect,
                                 uint64_t *collisionOut,
                                 uint64_t *itemBehaviorOut,
                                 uint64_t *widgetBehaviorOut,
                                 uint64_t *gravityOut);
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
        uint32_t oldCollectSettle = r_settle_us(0);
        iconCount = gl_icon_views_from_list(listView, iconViewCls, itemViews, ICON_CAP);
        r_settle_us(oldCollectSettle);
    }
    if (iconCount <= 0) return false;

    double originalAlpha = 1.0;
    if (!gl_get_double(listView, "alpha", &originalAlpha)) return false;
    uint64_t originalAlphaNumber = gl_number_with_double(originalAlpha);
    if (!r_is_objc_ptr(originalAlphaNumber)) return false;

    GL_CGRect listBounds = {0};
    gl_get_rect(listView, "bounds", &listBounds);

    GL_CGRect overlayFrame = {0};
    uint64_t overlay = gl_overlay_for_list_view(listView, &overlayFrame);
    if (!r_is_objc_ptr(overlay)) { gl_release(originalAlphaNumber); return false; }

    uint64_t snapshots = gl_new_remote("NSMutableArray");
    uint64_t plainSnapshots = gl_new_remote("NSMutableArray");
    uint64_t widgetSnapshots = gl_new_remote("NSMutableArray");
    uint64_t originalFrames = gl_new_remote("NSMutableArray");
    uint64_t liveItems = gl_new_remote("NSMutableArray");
    uint64_t liveParents = gl_new_remote("NSMutableArray");
    uint64_t liveFrames = gl_new_remote("NSMutableArray");
    if (!r_is_objc_ptr(snapshots) || !r_is_objc_ptr(plainSnapshots) ||
        !r_is_objc_ptr(widgetSnapshots) ||
        !r_is_objc_ptr(originalFrames) ||
        !r_is_objc_ptr(liveItems) || !r_is_objc_ptr(liveParents) ||
        !r_is_objc_ptr(liveFrames)) {
        r_msg2_main(overlay, "removeFromSuperview", 0, 0, 0, 0);
        gl_release(overlay);
        gl_release(originalAlphaNumber);
        if (snapshots) gl_release(snapshots);
        if (plainSnapshots) gl_release(plainSnapshots);
        if (widgetSnapshots) gl_release(widgetSnapshots);
        if (originalFrames) gl_release(originalFrames);
        if (liveItems) gl_release(liveItems);
        if (liveParents) gl_release(liveParents);
        if (liveFrames) gl_release(liveFrames);
        return false;
    }

    int added = 0, expected = 0, widgetCount = 0, miniIgnored = 0;
    bool captureFailed = false;
    const char *failReason = "";
    GL_CGRect capturedFrames[ICON_CAP] = {{0}};
    gl_safe_msg(listView, "layoutIfNeeded", 0, 0, 0, 0);
    uint32_t oldSettle = r_settle_us(0);
    GL_CGRect overlayBounds = {0.0, 0.0, overlayFrame.w, overlayFrame.h};
    for (int i = 0; i < iconCount; i++) {
        uint64_t icon = itemViews[i];
        if (!r_is_objc_ptr(icon) || gl_view_is_hidden(icon)) continue;
        GL_CGRect iconBounds;
        GL_CGRect iconInOverlay;
        if (!gl_get_rect(icon, "bounds", &iconBounds) || !gl_rect_valid(iconBounds)) continue;
        // Folder mini-icons / badges are not Home Screen items.
        if (iconBounds.w < 40.0 || iconBounds.h < 40.0) { miniIgnored++; continue; }
        if (!gl_convert_rect_to_view(icon, iconBounds, overlay, &iconInOverlay) ||
            !gl_rect_valid(iconInOverlay)) continue;
        if (!gl_rect_overlaps_bounds(iconInOverlay, overlayBounds)) continue;

        bool isWidget = gl_icon_view_is_widget(icon);
        if (isWidget && !config.includeWidgets) {
            // Snapshot hides the whole list (alpha 0): excluding a
            // widget here would make it vanish. Refuse the snapshot
            // group instead of applying a partial Home Screen.
            captureFailed = true;
            failReason = "widgets-excluded";
            break;
        }
        // An item that cannot fit the reference bounds, or that
        // already overlaps a captured neighbour, is ejected by the
        // collision solver on the first tick. Refuse the group
        // (home intact) instead of applying an ejection.
        if (iconInOverlay.w > overlayBounds.w + 4.0 ||
            iconInOverlay.h > overlayBounds.h + 4.0) {
            captureFailed = true;
            failReason = "item-larger-than-reference";
            printf("[GRAVITY] diag snapshot item %.0fx%.0f exceeds reference %.0fx%.0f (%s)\n",
                   iconInOverlay.w, iconInOverlay.h,
                   overlayBounds.w, overlayBounds.h,
                   isDock ? "dock" : "home");
            break;
        }
        bool overlaps = false;
        for (int k = 0; k < added; k++) {
            if (gl_rects_overlap(iconInOverlay, capturedFrames[k])) {
                overlaps = true;
                break;
            }
        }
        if (overlaps) {
            captureFailed = true;
            failReason = "initial-overlap";
            printf("[GRAVITY] diag snapshot item %d overlaps a captured neighbour (%s)\n",
                   added, isDock ? "dock" : "home");
            break;
        }
        expected++;
        if (isWidget) widgetCount++;
        uint64_t snapshot = gl_snapshot_for_view(icon, iconBounds, iconInOverlay);
        if (!r_is_objc_ptr(snapshot)) {
            captureFailed = true;
            failReason = "snapshot-refused";
            break;
        }
        r_msg2_main(overlay, "addSubview:", snapshot, 0, 0, 0);
        gl_array_add(snapshots, snapshot);
        if (isWidget) gl_array_add(widgetSnapshots, snapshot);
        else gl_array_add(plainSnapshots, snapshot);
        uint64_t frameValue = gl_value_with_rect(iconInOverlay);
        if (r_is_objc_ptr(frameValue)) {
            gl_array_add(originalFrames, frameValue);
            gl_release(frameValue);
        }
        capturedFrames[added] = iconInOverlay;
        added++;
    }
    r_settle_us(oldSettle);

    uint64_t animator = 0, collision = 0, itemBehavior = 0;
    uint64_t widgetBehavior = 0, gravity = 0;
    bool installed = false;
    if (!captureFailed && added > 0 && added == expected) {
        animator = gl_animator_for_reference_view(overlay);
        // Reference-bounds collision for both groups, overlay clips
        // (see gl_add_custom_boundary: the 720pt dock expansion and
        // unclipping are disabled until geometry is proven on device).
        installed = r_is_objc_ptr(animator) &&
            gl_install_behaviors(animator, snapshots, plainSnapshots,
                                 widgetSnapshots, config,
                                 (GL_CGRect){0, 0, 0, 0},
                                 &collision, &itemBehavior,
                                 &widgetBehavior, &gravity);
        if (!installed) {
            failReason = "behavior-install";
        } else {
            // ~250ms of physics, then verify size/position before the
            // real list is hidden: a failed group leaves alpha and the
            // Home Screen exactly as they were.
            gl_log_group_diag("snapshot", isDock, listView, animator,
                              gravity, snapshots, expected);
            if (!gl_verify_group_geometry("snapshot", isDock, snapshots,
                                          capturedFrames, added,
                                          overlayBounds)) {
                installed = false;
                failReason = "geometry-verify";
            }
        }
    }
    if (!installed) {
        printf("[GRAVITY] snapshot capture incomplete for %s (%d/%d widgets=%d miniIgnored=%d reason=%s); not applying.\n",
               isDock ? "dock" : "home screen", added, expected, widgetCount,
               miniIgnored, failReason[0] ? failReason : "empty");
        if (r_is_objc_ptr(animator))
            r_msg2_main(animator, "removeAllBehaviors", 0, 0, 0, 0);
        r_msg2_main(overlay, "removeFromSuperview", 0, 0, 0, 0);
        if (collision) gl_release(collision);
        if (itemBehavior) gl_release(itemBehavior);
        if (widgetBehavior) gl_release(widgetBehavior);
        if (gravity) gl_release(gravity);
        if (animator) gl_release(animator);
        gl_release(overlay);
        gl_release(originalAlphaNumber);
        gl_release(snapshots);
        gl_release(plainSnapshots);
        gl_release(widgetSnapshots);
        gl_release(originalFrames);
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
        if (widgetBehavior) gl_release(widgetBehavior);
        gl_release(gravity);
        gl_release(animator);
        gl_release(overlay);
        gl_release(originalAlphaNumber);
        gl_release(snapshots);
        gl_release(plainSnapshots);
        gl_release(widgetSnapshots);
        gl_release(originalFrames);
        gl_release(liveItems);
        gl_release(liveParents);
        gl_release(liveFrames);
        return false;
    }
    gl_dict_set(group, "animator", animator);
    gl_dict_set(group, "gravity", gravity);
    gl_dict_set(group, "itemBehavior", itemBehavior);
    if (widgetBehavior) gl_dict_set(group, "widgetBehavior", widgetBehavior);
    gl_dict_set(group, "collision", collision);
    gl_dict_set(group, "snapshots", snapshots);
    gl_dict_set(group, "items", snapshots);
    gl_dict_set(group, "widgetItems", widgetSnapshots);
    gl_dict_set(group, "originalFrames", originalFrames);
    gl_dict_set(group, "liveItems", liveItems);
    gl_dict_set(group, "liveParents", liveParents);
    gl_dict_set(group, "liveFrames", liveFrames);
    gl_dict_set(group, "listView", listView);
    gl_dict_set(group, "overlay", overlay);
    gl_dict_set(group, "originalAlpha", originalAlphaNumber);
    uint64_t mode = gl_number_with_double(0.0); // 0 = snapshot
    uint64_t dockFlag = gl_number_with_double(isDock ? 1.0 : 0.0);
    uint64_t widgetsNum = gl_number_with_double((double)widgetCount);
    uint64_t boundsValue = gl_value_with_rect(listBounds);
    if (mode) gl_dict_set(group, "mode", mode);
    if (dockFlag) gl_dict_set(group, "isDock", dockFlag);
    if (widgetsNum) gl_dict_set(group, "widgetCount", widgetsNum);
    if (boundsValue) gl_dict_set(group, "listBounds", boundsValue);
    gl_array_add(groups, group);
    gl_release(group);
    if (mode) gl_release(mode);
    if (dockFlag) gl_release(dockFlag);
    if (widgetsNum) gl_release(widgetsNum);
    if (boundsValue) gl_release(boundsValue);

    int n = __atomic_load_n(&s_gravity_ptr_count, __ATOMIC_RELAXED);
    if (n < 8) {
        s_gravity_ptrs[n] = gravity;
        __atomic_store_n(&s_gravity_ptr_count, n + 1, __ATOMIC_SEQ_CST);
    }

    // Hide the real list only now that the complete snapshot group is
    // installed and recorded for restore.
    gl_set_double(listView, "setAlpha:", 0.0);

    uint64_t behaviorCount = gl_array_count(gl_safe_msg(animator, "behaviors", 0, 0, 0, 0));
    {
        char listClass[96];
        gl_class_name(listView, listClass, sizeof(listClass));
        double listContentScale = -1;
        gl_get_double(listView, "iconContentScale", &listContentScale);
        printf("[GRAVITY] diag geometry %s snapshot listClass=%s listBounds=%.0f,%.0f %.0fx%.0f listContentScale=%.3f items=%d\n",
               isDock ? "dock" : "home", listClass,
               listBounds.x, listBounds.y, listBounds.w, listBounds.h,
               listContentScale, added);
    }
    printf("[GRAVITY] Captured %s snapshots: %d/%d item(s) widgets=%d miniIgnored=%d (%.0fx%.0f pt), behaviors=%llu overlayClips=%d\n",
           isDock ? "dock" : "home screen", added, expected, widgetCount,
           miniIgnored, overlayFrame.w, overlayFrame.h,
           (unsigned long long)behaviorCount,
           gl_get_bool(overlay, "clipsToBounds") ? 1 : 0);

    gl_release(collision);
    gl_release(itemBehavior);
    if (widgetBehavior) gl_release(widgetBehavior);
    gl_release(gravity);
    gl_release(animator);
    gl_release(overlay);
    gl_release(originalAlphaNumber);
    gl_release(snapshots);
    gl_release(plainSnapshots);
    gl_release(widgetSnapshots);
    gl_release(originalFrames);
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
// Installs collision + gravity over all items, one item behavior for
// plain icons and, when widgets are present, a second item behavior
// for widget items (no rotation, more friction/resistance: a tumbling
// 4x2 widget is unreadable and sweeps the whole page). Expected
// behavior count is 3, or 4 with widgets; anything less rolls back.
static bool gl_install_behaviors(uint64_t animator, uint64_t items,
                                 uint64_t plainItems,
                                 uint64_t widgetItems,
                                 GravityLiteConfig config,
                                 GL_CGRect boundaryRect,
                                 uint64_t *collisionOut,
                                 uint64_t *itemBehaviorOut,
                                 uint64_t *widgetBehaviorOut,
                                 uint64_t *gravityOut)
{
    bool hasWidgets = gl_array_count(widgetItems) > 0;
    uint64_t collision = gl_alloc_init_with_items("UICollisionBehavior", items);
    // The plain item behavior must contain ONLY non-widget items.
    // Widgets previously sat in both behaviors, so their friction /
    // resistance / elasticity applied twice (widget resistance reached
    // 0.5 + 0.5 = 1.0 at defaults): stacks barely fell and stuck
    // wherever the collision solver left them, while plain icons
    // settled at the bottom -- the split picture in the 2026-12-30
    // measurement. Collision and gravity still cover every item.
    uint64_t itemBehavior = gl_alloc_init_with_items("UIDynamicItemBehavior", plainItems);
    uint64_t widgetBehavior = hasWidgets
        ? gl_alloc_init_with_items("UIDynamicItemBehavior", widgetItems) : 0;
    uint64_t gravity = gl_alloc_init_with_items("UIGravityBehavior", items);
    if (!r_is_objc_ptr(collision) || !r_is_objc_ptr(itemBehavior) ||
        (hasWidgets && !r_is_objc_ptr(widgetBehavior)) ||
        !r_is_objc_ptr(gravity)) {
        printf("[GRAVITY] behavior creation failed (collision=%d item=%d widget=%d gravity=%d); not applying.\n",
               r_is_objc_ptr(collision), r_is_objc_ptr(itemBehavior),
               r_is_objc_ptr(widgetBehavior), r_is_objc_ptr(gravity));
        if (collision) gl_release(collision);
        if (itemBehavior) gl_release(itemBehavior);
        if (widgetBehavior) gl_release(widgetBehavior);
        if (gravity) gl_release(gravity);
        return false;
    }
    gl_set_bool(collision, "setTranslatesReferenceBoundsIntoBoundary:",
                !gl_add_custom_boundary(collision, boundaryRect));
    if (r_responds_main(collision, "setCollisionMode:")) {
        r_msg2_main(collision, "setCollisionMode:", 3, 0, 0, 0); // Everything
    }
    r_msg2_main(animator, "addBehavior:", collision, 0, 0, 0);

    // Resistance is capped well below the slider maximum: at the old
    // 0.5 default the fall was so damped it read as "not moving" in
    // the vphone measurement, and a settled pile then never slides
    // under tilt. The slider stays monotonic up to the cap.
    double plainResistance = fmin(config.resistance, 0.25);
    gl_set_double(itemBehavior, "setElasticity:", config.bounce);
    gl_set_double(itemBehavior, "setFriction:", config.friction);
    gl_set_double(itemBehavior, "setDensity:", 1.0);
    gl_set_double(itemBehavior, "setResistance:", plainResistance);
    gl_set_double(itemBehavior, "setAngularResistance:", config.angularResistance);
    gl_set_bool(itemBehavior, "setAllowsRotation:", config.allowsRotation);
    r_msg2_main(animator, "addBehavior:", itemBehavior, 0, 0, 0);

    if (hasWidgets) {
        gl_set_double(widgetBehavior, "setElasticity:", config.bounce);
        gl_set_double(widgetBehavior, "setFriction:",
                      fmin(0.75, config.friction + 0.25));
        gl_set_double(widgetBehavior, "setDensity:", 1.0);
        gl_set_double(widgetBehavior, "setResistance:",
                      fmin(0.4, plainResistance + 0.15));
        gl_set_double(widgetBehavior, "setAngularResistance:", 10.0);
        gl_set_bool(widgetBehavior, "setAllowsRotation:", false);
        r_msg2_main(animator, "addBehavior:", widgetBehavior, 0, 0, 0);
    }

    gl_set_double(gravity, "setAngle:", M_PI_2);
    gl_set_double(gravity, "setMagnitude:", config.magnitude);
    r_msg2_main(animator, "addBehavior:", gravity, 0, 0, 0);

    uint64_t expected = hasWidgets ? 4 : 3;
    uint64_t behaviorCount = gl_array_count(gl_safe_msg(animator, "behaviors", 0, 0, 0, 0));
    if (behaviorCount < expected) {
        printf("[GRAVITY] animator has %llu behavior(s), expected %llu; not applying.\n",
               (unsigned long long)behaviorCount,
               (unsigned long long)expected);
        r_msg2_main(animator, "removeAllBehaviors", 0, 0, 0, 0);
        gl_release(collision);
        gl_release(itemBehavior);
        if (widgetBehavior) gl_release(widgetBehavior);
        gl_release(gravity);
        return false;
    }
    *collisionOut = collision;
    *itemBehaviorOut = itemBehavior;
    *widgetBehaviorOut = widgetBehavior;
    *gravityOut = gravity;
    return true;
}

static void gl_rollback_live_group(uint64_t listView, uint64_t animator,
                                   uint64_t icons, uint64_t frames,
                                   uint64_t bounds, uint64_t transforms,
                                   uint64_t assertions, uint64_t scales)
{
    if (r_is_objc_ptr(animator)) {
        r_msg2_main(animator, "removeAllBehaviors", 0, 0, 0, 0);
    }
    uint64_t n = gl_array_count(icons);
    if (n > 256) n = 256;
    int foreign = 0;
    for (uint64_t i = 0; i < n; i++) {
        uint64_t icon = gl_array_object(icons, i);
        if (!r_is_objc_ptr(icon)) continue;
        // A view SpringBoard has since reused in another list (App
        // Library pod, folder, another page) is owned by that list
        // now: writing captured home geometry onto it, or re-adding
        // it here, is what enlarged pod icons and shrank folder
        // mini-grids (sim S4/S5). Leave foreign items untouched.
        uint64_t parent = gl_safe_msg(icon, "superview", 0, 0, 0, 0);
        if (r_is_objc_ptr(parent) && parent != listView) {
            foreign++;
            continue;
        }
        // Exact original geometry, in dependency order: bounds, then
        // transform, then frame. An identity transform reset alone
        // would leave a scaled icon enlarged until layout repaired it.
        GL_CGRect origBounds;
        if (gl_rect_from_value(gl_array_object(bounds, i), &origBounds) &&
            gl_rect_valid(origBounds)) {
            gl_set_rect(icon, "setBounds:", origBounds);
        }
        GL_CGAffineTransform origTransform;
        if (gl_transform_from_array(transforms, i, &origTransform)) {
            gl_set_transform(icon, origTransform);
        } else {
            gl_reset_transform(icon);
        }
        GL_CGRect frame;
        uint64_t frameValue = gl_array_object(frames, i);
        if (gl_rect_from_value(frameValue, &frame) && gl_rect_valid(frame)) {
            gl_set_rect(icon, "setFrame:", frame);
        }
        // iconContentScale last: setBounds:/setFrame: can trigger
        // _updateIconContentScale, so the captured scale is re-asserted
        // after geometry, not before it.
        double origScale = -1;
        if (i < gl_array_count(scales) &&
            gl_get_double(gl_array_object(scales, i), "doubleValue",
                          &origScale) && origScale > 0) {
            gl_set_double(icon, "setIconContentScale:", origScale);
        }
    }
    if (foreign > 0) {
        printf("[GRAVITY] diag rollback: %d item(s) reused in another list, left untouched\n",
               foreign);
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
    if (gl_get_bool(listView, "isEditing")) {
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

    // items = physics items (direct subviews of listView only; a
    // nested icon view fails the live group to the snapshot path,
    // whose item is a normalized plain view). boundsArr/transformsArr
    // hold each item's exact original geometry for restore.
    uint64_t items = gl_new_remote("NSMutableArray");
    uint64_t plainItems = gl_new_remote("NSMutableArray");
    uint64_t iconViews = gl_new_remote("NSMutableArray");
    uint64_t widgetItems = gl_new_remote("NSMutableArray");
    uint64_t frames = gl_new_remote("NSMutableArray");
    uint64_t boundsArr = gl_new_remote("NSMutableArray");
    uint64_t transformsArr = gl_new_remote("NSMutableArray");
    uint64_t scalesArr = gl_new_remote("NSMutableArray");
    uint64_t assertions = gl_new_remote("NSMutableArray");
    if (!r_is_objc_ptr(items) || !r_is_objc_ptr(plainItems) ||
        !r_is_objc_ptr(iconViews) ||
        !r_is_objc_ptr(widgetItems) || !r_is_objc_ptr(frames) ||
        !r_is_objc_ptr(boundsArr) || !r_is_objc_ptr(transformsArr) ||
        !r_is_objc_ptr(scalesArr) ||
        !r_is_objc_ptr(assertions)) {
        if (items) gl_release(items);
        if (plainItems) gl_release(plainItems);
        if (iconViews) gl_release(iconViews);
        if (widgetItems) gl_release(widgetItems);
        if (frames) gl_release(frames);
        if (boundsArr) gl_release(boundsArr);
        if (transformsArr) gl_release(transformsArr);
        if (scalesArr) gl_release(scalesArr);
        if (assertions) gl_release(assertions);
        return false;
    }

    int expected = 0, widgetCount = 0, nestedWidgets = 0;
    int miniIgnored = 0, widgetsExcluded = 0;
    bool captureFailed = false;
    const char *failReason = "";
    uint64_t seenItems[ICON_CAP] = {0};
    int seenCount = 0;
    GL_CGRect capturedFrames[ICON_CAP] = {{0}};
    uint64_t reason = gl_key("Cyanide Gravity Lite");
    // Context scale of this list (SBIconListView.iconContentScale,
    // 24A446). Every captured icon must carry the same scale: an icon
    // reused from a mini context (App Library pod, folder mini-grid)
    // keeps its stale iconContentScale while layout is paused, which
    // is the measured picture -- normal folder frame, ~0.5x mini-grid
    // in the top-left; full-size icons overlapping in pods (sim
    // S4/S5). The old gate never read iconContentScale, and stop
    // never restored it.
    double listContentScale = -1;
    gl_get_double(listView, "iconContentScale", &listContentScale);
    double scaleMin = 1e9, scaleMax = -1;
    uint32_t oldSettle = r_settle_us(0);
    for (int i = 0; i < iconCount; i++) {
        uint64_t icon = itemViews[i];
        if (!r_is_objc_ptr(icon) || gl_view_is_hidden(icon)) continue;
        GL_CGRect frame;
        if (!gl_get_rect(icon, "frame", &frame) || !gl_rect_valid(frame)) continue;
        // Folder mini-icons / accessories are not Home Screen items;
        // counting them would poison the whole live group.
        if (frame.w < 40.0 || frame.h < 40.0) { miniIgnored++; continue; }
        bool isWidget = gl_icon_view_is_widget(icon);
        if (isWidget && !config.includeWidgets) { widgetsExcluded++; continue; }

        uint64_t parent = gl_safe_msg(icon, "superview", 0, 0, 0, 0);
        uint64_t item = icon;
        GL_CGRect itemFrame = frame;
        if (parent != listView) {
            // Nested icon view (widget container etc.): riding the
            // ancestor container was the full-form path, but the
            // container's geometry/layout is not paused and not
            // verified. Disabled 2026-12-30 for basic operation:
            // the snapshot group captures the icon view itself as a
            // normalized plain view instead.
            if (isWidget) nestedWidgets++;
            captureFailed = true;
            failReason = isWidget ? "nested-widget-unsafe"
                                  : "nested-nonwidget";
            break;
        }
        if (!gl_rect_overlaps_bounds(frame, listBounds)) {
            continue; // prefetched/off-page icon in the same list
        }
        // Geometry gate: only identity-scale items may go live (see
        // gl_geometry_is_animator_safe). A scaled SBIconView handed
        // to the animator is enlarged by the transform overwrite and
        // ejected by initial overlap; the snapshot path normalizes
        // it instead. The diag line is the on-device proof of which
        // geometry SpringBoard actually presents.
        GL_CGRect itemBounds = {0};
        GL_CGAffineTransform itemTransform = {0};
        if (!gl_get_rect(item, "bounds", &itemBounds) ||
            !gl_get_transform(item, &itemTransform) ||
            !gl_geometry_is_animator_safe(itemFrame, itemBounds,
                                          itemTransform)) {
            double contentScale = -1;
            gl_get_double(icon, "iconContentScale", &contentScale);
            printf("[GRAVITY] diag live geometry refused (%s item %d): frame %.0f,%.0f %.0fx%.0f bounds %.0f,%.0f %.0fx%.0f scale=%.3f iconContentScale=%.3f; snapshot fallback\n",
                   isDock ? "dock" : "home", expected,
                   itemFrame.x, itemFrame.y, itemFrame.w, itemFrame.h,
                   itemBounds.x, itemBounds.y, itemBounds.w, itemBounds.h,
                   gl_transform_scale(itemTransform), contentScale);
            captureFailed = true;
            failReason = "geometry-mismatch";
            break;
        }
        double itemContentScale = -1;
        if (!gl_get_double(item, "iconContentScale", &itemContentScale) ||
            !(itemContentScale > 0.0) || itemContentScale > 1.02 ||
            (listContentScale > 0.0 &&
             fabs(itemContentScale - listContentScale) > 0.05)) {
            printf("[GRAVITY] diag live content-scale refused (%s item %d): iconContentScale=%.3f listContentScale=%.3f frame %.0fx%.0f bounds %.0fx%.0f; snapshot fallback\n",
                   isDock ? "dock" : "home", expected,
                   itemContentScale, listContentScale,
                   itemFrame.w, itemFrame.h, itemBounds.w, itemBounds.h);
            captureFailed = true;
            failReason = "content-scale-mismatch";
            break;
        }
        if (itemContentScale < scaleMin) scaleMin = itemContentScale;
        if (itemContentScale > scaleMax) scaleMax = itemContentScale;
        if (itemFrame.w > listBounds.w + 4.0 ||
            itemFrame.h > listBounds.h + 4.0) {
            printf("[GRAVITY] diag live item %.0fx%.0f exceeds list %.0fx%.0f (%s); snapshot fallback\n",
                   itemFrame.w, itemFrame.h, listBounds.w, listBounds.h,
                   isDock ? "dock" : "home");
            captureFailed = true;
            failReason = "item-larger-than-reference";
            break;
        }
        bool overlaps = false;
        for (int k = 0; k < seenCount; k++) {
            if (gl_rects_overlap(itemFrame, capturedFrames[k])) {
                overlaps = true;
                break;
            }
        }
        if (overlaps) {
            captureFailed = true;
            failReason = "initial-overlap";
            printf("[GRAVITY] diag live item %d overlaps a captured neighbour (%s); snapshot fallback\n",
                   expected, isDock ? "dock" : "home");
            break;
        }
        if (gl_ptr_seen(item, seenItems, seenCount)) {
            captureFailed = true; failReason = "duplicate-item"; break;
        }
        expected++;
        if (isWidget) widgetCount++;
        uint64_t frameValue = gl_value_with_rect(itemFrame);
        if (!r_is_objc_ptr(frameValue) || !r_is_objc_ptr(reason)) {
            captureFailed = true; failReason = "frame-value";
            if (frameValue) gl_release(frameValue);
            break;
        }
        uint64_t assertion = r_msg2_main(listView, "pauseLayoutForIconView:forReason:",
                                         icon, reason, 0, 0);
        bool paused = r_is_objc_ptr(assertion) &&
            (r_msg2_main(listView, "isLayoutPausedForIconView:", icon, 0, 0, 0) & 0xff);
        if (!paused) {
            captureFailed = true; failReason = "pause-assertion";
            gl_release(frameValue);
            if (r_is_objc_ptr(assertion)) {
                gl_safe_msg(listView, "removePauseLayoutAssertion:", assertion, 0, 0, 0);
            }
            break;
        }
        capturedFrames[seenCount] = itemFrame;
        seenItems[seenCount++] = item;
        gl_array_add(items, item);
        gl_array_add(iconViews, icon);
        if (isWidget) gl_array_add(widgetItems, item);
        else gl_array_add(plainItems, item);
        gl_array_add(frames, frameValue);
        uint64_t boundsValue = gl_value_with_rect(itemBounds);
        if (r_is_objc_ptr(boundsValue)) {
            gl_array_add(boundsArr, boundsValue);
            gl_release(boundsValue);
        }
        gl_array_add_transform(transformsArr, itemTransform);
        uint64_t scaleValue = gl_number_with_double(itemContentScale);
        if (r_is_objc_ptr(scaleValue)) {
            gl_array_add(scalesArr, scaleValue);
            gl_release(scaleValue);
        }
        gl_array_add(assertions, assertion);
        gl_release(frameValue);
    }
    r_settle_us(oldSettle);
    if (reason) gl_release(reason);

    int added = (int)gl_array_count(items);
    if (captureFailed || added <= 0 || added != expected) {
        printf("[GRAVITY] live capture incomplete for %s (%d/%d widgets=%d nestedWidgets=%d miniIgnored=%d widgetsExcluded=%d reason=%s); snapshot fallback.\n",
               isDock ? "dock" : "home screen", added, expected, widgetCount,
               nestedWidgets, miniIgnored, widgetsExcluded,
               failReason[0] ? failReason : "empty");
        gl_rollback_live_group(listView, 0, items, frames, boundsArr, transformsArr, assertions, scalesArr);
        gl_release(items);
        gl_release(plainItems);
        gl_release(iconViews);
        gl_release(widgetItems);
        gl_release(frames);
        gl_release(boundsArr);
        gl_release(transformsArr);
        gl_release(scalesArr);
        gl_release(assertions);
        return false;
    }

    {
        char listClass[96];
        gl_class_name(listView, listClass, sizeof(listClass));
        printf("[GRAVITY] diag geometry %s listClass=%s listBounds=%.0f,%.0f %.0fx%.0f listContentScale=%.3f items=%d contentScaleRange=%.3f..%.3f sampleFrame=%.0f,%.0f %.0fx%.0f\n",
               isDock ? "dock" : "home", listClass,
               listBounds.x, listBounds.y, listBounds.w, listBounds.h,
               listContentScale, added,
               scaleMax >= 0 ? scaleMin : -1, scaleMax,
               capturedFrames[0].x, capturedFrames[0].y,
               capturedFrames[0].w, capturedFrames[0].h);
    }
    uint64_t animator = gl_animator_for_reference_view(listView);
    uint64_t collision = 0, itemBehavior = 0, widgetBehavior = 0, gravity = 0;
    if (!r_is_objc_ptr(animator) ||
        !gl_install_behaviors(animator, items, plainItems, widgetItems,
                              config, (GL_CGRect){0, 0, 0, 0},
                              &collision, &itemBehavior, &widgetBehavior,
                              &gravity)) {
        printf("[GRAVITY] live physics install failed for %s; snapshot fallback.\n",
               isDock ? "dock" : "home screen");
        gl_rollback_live_group(listView, animator, items, frames, boundsArr, transformsArr, assertions, scalesArr);
        if (animator) gl_release(animator);
        gl_release(items);
        gl_release(plainItems);
        gl_release(iconViews);
        gl_release(widgetItems);
        gl_release(frames);
        gl_release(boundsArr);
        gl_release(transformsArr);
        gl_release(scalesArr);
        gl_release(assertions);
        return false;
    }

    for (uint64_t i = 0; i < gl_array_count(items); i++) {
        uint64_t item = gl_array_object(items, i);
        if (r_is_objc_ptr(item)) {
            gl_safe_msg(animator, "updateItemUsingCurrentState:", item, 0, 0, 0);
        }
    }
    gl_log_group_diag("in-place", isDock, listView, animator, gravity, items, expected);
    if (!gl_verify_group_geometry("in-place", isDock, items,
                                  capturedFrames, added, listBounds)) {
        printf("[GRAVITY] live geometry verify failed for %s; rolled back, snapshot fallback.\n",
               isDock ? "dock" : "home screen");
        gl_rollback_live_group(listView, animator, items, frames, boundsArr, transformsArr, assertions, scalesArr);
        gl_release(collision);
        gl_release(itemBehavior);
        if (widgetBehavior) gl_release(widgetBehavior);
        gl_release(gravity);
        gl_release(animator);
        gl_release(items);
        gl_release(plainItems);
        gl_release(iconViews);
        gl_release(widgetItems);
        gl_release(frames);
        gl_release(boundsArr);
        gl_release(transformsArr);
        gl_release(scalesArr);
        gl_release(assertions);
        return false;
    }

    uint64_t group = gl_new_remote("NSMutableDictionary");
    if (!r_is_objc_ptr(group)) {
        gl_rollback_live_group(listView, animator, items, frames, boundsArr, transformsArr, assertions, scalesArr);
        gl_release(collision);
        gl_release(itemBehavior);
        if (widgetBehavior) gl_release(widgetBehavior);
        gl_release(gravity);
        gl_release(animator);
        gl_release(items);
        gl_release(plainItems);
        gl_release(iconViews);
        gl_release(widgetItems);
        gl_release(frames);
        gl_release(boundsArr);
        gl_release(transformsArr);
        gl_release(scalesArr);
        gl_release(assertions);
        return false;
    }
    // Reordering/drag while physics owns center/transform fights the
    // animator; disable it for the group and restore the exact
    // original on stop. Taps still work (real icons stay interactive).
    // Long-press editing is handled by the watchdog: it restores
    // before jiggle layout can fight physics, then re-applies after.
    double originalAllowsReordering = 1.0;
    if (r_responds_main(listView, "allowsReordering")) {
        originalAllowsReordering = gl_get_bool(listView, "allowsReordering") ? 1.0 : 0.0;
        gl_set_bool(listView, "setAllowsReordering:", false);
    }
    // No clipsToBounds clearing and no boundary expansion (disabled
    // 2026-12-30, see gl_add_custom_boundary): Dock icons stay inside
    // the dock strip, so the Dock can never end up empty with its
    // icons ejected/clipped elsewhere. clipViews/clipValues stay
    // empty; stop/watchdog handling of them is a no-op for new groups
    // and still restores groups recorded by older builds.
    uint64_t clipViews = 0, clipValues = 0;
    uint64_t mode = gl_number_with_double(1.0); // 1 = live in-place
    uint64_t dockFlag = gl_number_with_double(isDock ? 1.0 : 0.0);
    uint64_t widgetsNum = gl_number_with_double((double)widgetCount);
    uint64_t boundsValue = gl_value_with_rect(listBounds);
    uint64_t reordering = gl_number_with_double(originalAllowsReordering);
    gl_dict_set(group, "animator", animator);
    gl_dict_set(group, "gravity", gravity);
    gl_dict_set(group, "itemBehavior", itemBehavior);
    if (widgetBehavior) gl_dict_set(group, "widgetBehavior", widgetBehavior);
    gl_dict_set(group, "collision", collision);
    gl_dict_set(group, "items", items);
    gl_dict_set(group, "icons", items);
    gl_dict_set(group, "iconViews", iconViews);
    gl_dict_set(group, "widgetItems", widgetItems);
    gl_dict_set(group, "originalFrames", frames);
    gl_dict_set(group, "originalBounds", boundsArr);
    gl_dict_set(group, "originalTransforms", transformsArr);
    gl_dict_set(group, "originalContentScales", scalesArr);
    gl_dict_set(group, "pauseAssertions", assertions);
    gl_dict_set(group, "listView", listView);
    if (mode) gl_dict_set(group, "mode", mode);
    if (dockFlag) gl_dict_set(group, "isDock", dockFlag);
    if (widgetsNum) gl_dict_set(group, "widgetCount", widgetsNum);
    if (boundsValue) gl_dict_set(group, "listBounds", boundsValue);
    if (reordering) gl_dict_set(group, "originalAllowsReordering", reordering);
    if (r_is_objc_ptr(clipViews)) gl_dict_set(group, "clipViews", clipViews);
    if (r_is_objc_ptr(clipValues)) gl_dict_set(group, "clipValues", clipValues);
    gl_array_add(groups, group);
    gl_release(group);
    if (mode) gl_release(mode);
    if (dockFlag) gl_release(dockFlag);
    if (widgetsNum) gl_release(widgetsNum);
    if (boundsValue) gl_release(boundsValue);
    if (reordering) gl_release(reordering);
    if (clipViews) gl_release(clipViews);
    if (clipValues) gl_release(clipValues);

    int n = __atomic_load_n(&s_gravity_ptr_count, __ATOMIC_RELAXED);
    if (n < 8) {
        s_gravity_ptrs[n] = gravity;
        __atomic_store_n(&s_gravity_ptr_count, n + 1, __ATOMIC_SEQ_CST);
    }
    printf("[GRAVITY] Live %s icons under physics: %d/%d item(s) widgets=%d nestedWidgets=%d miniIgnored=%d widgetsExcluded=%d allowsReordering=0 (%.0fx%.0f pt)\n",
           isDock ? "dock" : "home screen", added, expected, widgetCount,
           nestedWidgets, miniIgnored, widgetsExcluded,
           listBounds.w, listBounds.h);
    gl_release(collision);
    gl_release(itemBehavior);
    if (widgetBehavior) gl_release(widgetBehavior);
    gl_release(gravity);
    gl_release(animator);
    gl_release(items);
    gl_release(plainItems);
    gl_release(iconViews);
    gl_release(widgetItems);
    gl_release(frames);
    gl_release(boundsArr);
    gl_release(transformsArr);
    gl_release(scalesArr);
    gl_release(assertions);
    return true;
}

static bool gl_build_group(uint64_t groups,
                           uint64_t listView,
                           uint64_t iconViewCls,
                           GravityLiteConfig config,
                           bool isDock)
{
    // Never capture an App Library pod / stack-configuration list, on
    // either path (see gl_list_is_library_or_stack). Explicit log, no
    // silent degradation: the caller leaves that surface untouched.
    if (gl_list_is_library_or_stack(listView)) {
        char listClass[96];
        gl_class_name(listView, listClass, sizeof(listClass));
        printf("[GRAVITY] diag build refused: %s listClass=%s is library/stack, not capturing\n",
               isDock ? "dock" : "home", listClass);
        return false;
    }
    if (gl_build_group_live(groups, listView, iconViewCls, config, isDock)) {
        return true;
    }
    printf("[GRAVITY] diag %s: live in-place refused, snapshot fallback (explicit)\n",
           isDock ? "dock" : "home");
    return gl_build_group_snapshot(groups, listView, iconViewCls, config, isDock);
}

// Restore contract (the pass condition): behaviors off, live item
// bounds/transforms/frames back to the captured originals, any
// item SpringBoard moved out of its list re-added to that list,
// pause assertions removed, allowsReordering / clipsToBounds /
// alpha restored to the exact saved values, overlay removed, then
// SpringBoard's own layout recomputes placement from its untouched
// model (page, Dock, folder and widget arrangement included).
// Idempotent: stopping with no state only sweeps orphan overlays.
bool gravitylite_stop_in_session(void)
{
    s_dock_omitted = false;
    __atomic_store_n(&s_gravity_ptr_count, 0, __ATOMIC_SEQ_CST);
    memset(s_gravity_ptrs, 0, sizeof(s_gravity_ptrs));
    s_stop_count++;

    uint64_t ctrl = gl_icon_controller();
    if (!r_is_objc_ptr(ctrl)) {
        printf("[GRAVITY] stop #%d: SBIconController missing\n", s_stop_count);
        return false;
    }

    uint64_t state = gl_get_state(ctrl);
    if (!r_is_objc_ptr(state)) {
        int orphans = gl_cleanup_gravity_overlays_in_app_windows();
        printf("[GRAVITY] diag stop #%d: no state, orphanOverlaysRemoved=%d\n",
               s_stop_count, orphans);
        return true;
    }

    uint64_t groups = gl_dict_get(state, "groups");
    uint64_t count = gl_array_count(groups);
    if (count > 64) count = 64;
    int restoredIcons = 0, repairedParents = 0, assertionsRemoved = 0;
    int foreignItems = 0;
    int clipsRestored = 0;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t group = gl_array_object(groups, i);
        uint64_t animator  = gl_dict_get(group, "animator");
        uint64_t items     = gl_dict_get(group, "items");
        if (!r_is_objc_ptr(items)) items = gl_dict_get(group, "icons");
        if (!r_is_objc_ptr(items)) items = gl_dict_get(group, "snapshots");
        uint64_t liveItems = gl_dict_get(group, "liveItems");
        uint64_t liveParents = gl_dict_get(group, "liveParents");
        uint64_t liveFrames = gl_dict_get(group, "liveFrames");
        uint64_t sources   = gl_dict_get(group, "sources");
        uint64_t pauseAssertions = gl_dict_get(group, "pauseAssertions");
        uint64_t originalFrames  = gl_dict_get(group, "originalFrames");
        uint64_t originalBounds  = gl_dict_get(group, "originalBounds");
        uint64_t originalTransforms = gl_dict_get(group, "originalTransforms");
        uint64_t originalScales = gl_dict_get(group, "originalContentScales");
        uint64_t originalScalesCount = gl_array_count(originalScales);
        uint64_t listView  = gl_dict_get(group, "listView");
        uint64_t overlay   = gl_dict_get(group, "overlay");
        double modeValue = -1, dockValue = -1, widgetValue = 0;
        gl_get_double(gl_dict_get(group, "mode"), "doubleValue", &modeValue);
        gl_get_double(gl_dict_get(group, "isDock"), "doubleValue", &dockValue);
        gl_get_double(gl_dict_get(group, "widgetCount"), "doubleValue", &widgetValue);
        bool isLive = modeValue > 0.5 || r_is_objc_ptr(pauseAssertions);

        if (r_is_objc_ptr(animator)) {
            r_msg2_main(animator, "removeAllBehaviors", 0, 0, 0, 0);
        }

        uint64_t n = gl_array_count(items);
        if (n > 256) n = 256;
        for (uint64_t j = 0; j < n; j++) {
            uint64_t item = gl_array_object(items, j);
            if (!r_is_objc_ptr(item)) continue;
            if (!isLive) gl_reset_transform(item);
            restoredIcons++;
        }

        if (isLive && r_is_objc_ptr(listView)) {
            for (uint64_t j = 0; j < n; j++) {
                uint64_t item = gl_array_object(items, j);
                if (!r_is_objc_ptr(item)) continue;
                // Repair only a truly orphaned item (no superview).
                // An item with a DIFFERENT superview was reused by
                // SpringBoard in another list (pod/folder/page):
                // stealing it back and writing captured geometry on
                // it is the measured enlargement/shrink mechanism
                // (sim S4/S5). Leave foreign items untouched; the
                // pause assertion removal + layout below lets
                // SpringBoard recompute its own list from the model.
                uint64_t parent = gl_safe_msg(item, "superview", 0, 0, 0, 0);
                if (r_is_objc_ptr(parent) && parent != listView) {
                    foreignItems++;
                    continue;
                }
                if (!r_is_objc_ptr(parent)) {
                    r_msg2_main(listView, "addSubview:", item, 0, 0, 0);
                    repairedParents++;
                }
                // Exact original geometry (bounds -> transform ->
                // frame), so no enlarged frame/bounds/transform can
                // survive Deactivate/Restore even if SpringBoard's
                // layout pass does not run. Groups recorded by older
                // builds have no stored bounds/transform: identity +
                // frame + layout, as before.
                GL_CGRect origBounds;
                if (gl_rect_from_value(gl_array_object(originalBounds, j),
                                       &origBounds) &&
                    gl_rect_valid(origBounds)) {
                    gl_set_rect(item, "setBounds:", origBounds);
                }
                GL_CGAffineTransform origTransform;
                if (gl_transform_from_array(originalTransforms, j,
                                            &origTransform)) {
                    gl_set_transform(item, origTransform);
                } else {
                    gl_reset_transform(item);
                }
                GL_CGRect frame;
                if (gl_rect_from_value(gl_array_object(originalFrames, j), &frame) &&
                    gl_rect_valid(frame)) {
                    gl_set_rect(item, "setFrame:", frame);
                }
                // iconContentScale last (setBounds:/setFrame: can
                // trigger _updateIconContentScale). Older groups have
                // no stored scale: layout below recomputes it.
                double origScale = -1;
                if (j < originalScalesCount &&
                    gl_get_double(gl_array_object(originalScales, j),
                                  "doubleValue", &origScale) &&
                    origScale > 0) {
                    gl_set_double(item, "setIconContentScale:", origScale);
                }
            }
            uint64_t an = gl_array_count(pauseAssertions);
            if (an > 256) an = 256;
            for (uint64_t j = 0; j < an; j++) {
                uint64_t assertion = gl_array_object(pauseAssertions, j);
                if (r_is_objc_ptr(assertion)) {
                    gl_safe_msg(listView, "removePauseLayoutAssertion:",
                                assertion, 0, 0, 0);
                    assertionsRemoved++;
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
                    clipsRestored++;
                }
            }
        }
        gl_restore_live_items(liveItems, liveParents, liveFrames);
        gl_set_array_views_alpha(sources, 1.0);
        double alphaRestored = -1;
        if (r_is_objc_ptr(listView)) {
            uint64_t alphaNumber = gl_dict_get(group, "originalAlpha");
            if (r_is_objc_ptr(alphaNumber)) {
                double stored = 1.0;
                if (gl_get_double(alphaNumber, "doubleValue", &stored)) {
                    gl_set_double(listView, "setAlpha:", stored);
                    alphaRestored = stored;
                }
            }
            gl_layout_list_view(listView);
        }
        if (r_is_objc_ptr(overlay)) {
            r_msg2_main(overlay, "removeFromSuperview", 0, 0, 0, 0);
        }
        // Restore verification sample: first live item frame vs its
        // captured original (layout animation may still be settling,
        // so this is a diag delta, not a pass/fail gate).
        GL_CGRect sampleNow = {0}, sampleOrig = {0};
        if (isLive && n > 0) {
            gl_get_rect(gl_array_object(items, 0), "frame", &sampleNow);
            gl_rect_from_value(gl_array_object(originalFrames, 0), &sampleOrig);
        }
        printf("[GRAVITY] diag stop group %llu/%llu mode=%s dock=%d items=%llu widgets=%.0f alphaRestored=%.2f sampleDelta=%.1f,%.1f sampleSizeDelta=%.1f,%.1f\n",
               (unsigned long long)(i + 1), (unsigned long long)count,
               isLive ? "live" : "snapshot", dockValue > 0.5 ? 1 : 0,
               (unsigned long long)n, widgetValue, alphaRestored,
               sampleNow.x - sampleOrig.x, sampleNow.y - sampleOrig.y,
               sampleNow.w - sampleOrig.w, sampleNow.h - sampleOrig.h);
    }
    gl_set_state(ctrl, 0);
    int orphans = gl_cleanup_gravity_overlays_in_app_windows();
    printf("[GRAVITY] Restored %d icons (stop #%d groups=%llu assertionsRemoved=%d repairedParents=%d foreignItems=%d clipsRestored=%d orphanOverlays=%d).\n",
           restoredIcons, s_stop_count, (unsigned long long)count,
           assertionsRemoved, repairedParents, foreignItems, clipsRestored, orphans);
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
    if (!(config.shakeSensitivity > 0.0)) config.shakeSensitivity = 1.0;
    if (config.shakeSensitivity > 3.0) config.shakeSensitivity = 3.0;
    s_apply_count++;
    s_pending_reapply = false;
    printf("[GRAVITY] diag apply #%d config dock=%d widgets=%d shake=%d shakeSensitivity=%.2f magnitude=%.2f bounce=%.2f friction=%.2f resistance=%.2f angular=%.2f rotation=%d\n",
           s_apply_count, config.includeDock ? 1 : 0,
           config.includeWidgets ? 1 : 0, config.shakeEnabled ? 1 : 0,
           config.shakeSensitivity, config.magnitude, config.bounce,
           config.friction, config.resistance, config.angularResistance,
           config.allowsRotation ? 1 : 0);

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
    printf("[GRAVITY] build=in-place-v4 path=live-in-place-first widgets=live shake=feed watchdog=on\n");
    printf("[GRAVITY] Resolving SpringBoard icon lists...\n");

    uint64_t mgr = gl_icon_manager(ctrl);
    // Editing/jiggle owns icon layout (drag, placeholders, delete
    // badges). Applying physics into it -- live or snapshot -- risks
    // a half-broken Home Screen, so refuse whole and let the
    // watchdog re-apply after editing ends. SBHIconManager.isEditing
    // and SBIconListView.isEditing are both declared in 24A446.
    if (gl_get_bool(mgr, "isEditing")) {
        printf("[GRAVITY] apply #%d refused: editing mode (iconManager.isEditing=1); not applying, re-apply pending.\n",
               s_apply_count);
        s_pending_reapply = true;
        s_pending_attempts = 0;
        return false;
    }

    uint64_t state = gl_new_remote("NSMutableDictionary");
    uint64_t groups = gl_new_remote("NSMutableArray");
    if (!r_is_objc_ptr(state) || !r_is_objc_ptr(groups)) {
        if (state) gl_release(state);
        if (groups) gl_release(groups);
        printf("[GRAVITY] state allocation failed\n");
        return false;
    }

    uint64_t dockListView = gl_dock_list_view(ctrl, mgr);

    // Direct list only: the current root page, or the open folder's
    // list, plus the Dock. The old form also shopped every
    // SBIconListView in the windows as a fallback candidate -- which
    // includes App Library pod lists and other pages (all
    // SBIconListView subclasses, 24A446). If the home build failed,
    // gravity could land on a pod list instead: home untouched, pod
    // icons under physics, and the watchdog (desired=home !=
    // captured=pod) restore+re-applying in a loop (sim S9). That
    // shopping also cost a full window BFS probe per candidate on
    // every apply. No candidate shopping, no partial apply: if the
    // direct list cannot be captured safely, nothing is applied and
    // the log says why.
    if (gl_library_or_today_visible(mgr)) {
        printf("[GRAVITY] apply #%d refused: App Library/Today visible; not applying, re-apply pending.\n",
               s_apply_count);
        s_pending_reapply = true;
        s_pending_attempts = 0;
        gl_release(groups);
        gl_release(state);
        return false;
    }
    uint64_t direct = 0;
    for (int attempt = 0; attempt < 12 && !r_is_objc_ptr(direct); attempt++) {
        direct = gl_current_root_list_view(ctrl, mgr);
        if (!r_is_objc_ptr(direct)) usleep(100000);
    }
    bool homeBuilt = false;
    uint64_t homeListView = 0;
    if (r_is_objc_ptr(direct)) {
        char listClass[96];
        gl_class_name(direct, listClass, sizeof(listClass));
        int visibleRect = gl_view_has_visible_window_rect(direct) ? 1 : 0;
        printf("[GRAVITY] diag direct list=0x%llx listClass=%s visibleRect=%d dockList=0x%llx\n",
               (unsigned long long)direct, listClass, visibleRect,
               (unsigned long long)dockListView);
        if (!visibleRect) {
            printf("[GRAVITY] apply #%d refused: direct list not visible; not applying.\n",
                   s_apply_count);
        } else if (gl_build_group(groups, direct, iconViewCls, config, false)) {
            homeBuilt = true;
            homeListView = direct;
        }
    }
    if (!homeBuilt) {
        printf("[GRAVITY] Home screen icon list could not be captured safely; not applying (no partial apply).\n");
        gl_release(groups);
        gl_release(state);
        return false;
    }

    bool dockBuilt = false;
    if (!config.includeDock) s_dock_omitted = false;
    if (config.includeDock) {
        if (!r_is_objc_ptr(dockListView) || dockListView == homeListView ||
            !gl_build_group(groups, dockListView, iconViewCls, config, true)) {
            // Dock could not be made safe (geometry/verify/capture):
            // leave the Dock completely untouched and run home-only,
            // explicitly. The 2026-12-30 measurement was an empty
            // Dock; a normal Dock plus falling home icons is the
            // safe basic form, and the log says the Dock was omitted
            // rather than silently degrading. The watchdog's dock
            // composition check is told via the group list (no dock
            // group) -- see healthcheck: it must not re-apply in a
            // loop trying to add the Dock back.
            printf("[GRAVITY] Dock icons could not be captured safely; Dock left untouched, home-only gravity.\n");
            dockBuilt = false;
            s_dock_omitted = true;
        } else {
            dockBuilt = true;
            s_dock_omitted = false;
        }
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

bool gravitylite_pulse_in_session(double force, double angle)
{
    if (!(force > 0.0)) force = 1.0;
    if (force > 20.0) force = 20.0;
    if (!(angle == angle)) angle = M_PI_2;

    uint64_t ctrl = gl_icon_controller_quick();
    uint64_t state = r_is_objc_ptr(ctrl) ? gl_get_state(ctrl) : 0;
    if (!r_is_objc_ptr(state)) {
        printf("[GRAVITY] diag pulse: no state (force=%.2f angle=%.2f)\n",
               force, angle);
        return false;
    }
    uint64_t pushCls = r_class("UIPushBehavior");
    if (!r_is_objc_ptr(pushCls)) return false;

    uint64_t groups = gl_dict_get(state, "groups");
    uint64_t count = gl_array_count(groups);
    if (count > 64) count = 64;

    int pulses = 0, itemsTotal = 0;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t group = gl_array_object(groups, i);
        uint64_t animator = gl_dict_get(group, "animator");
        uint64_t items = gl_dict_get(group, "items");
        if (!r_is_objc_ptr(items)) items = gl_dict_get(group, "icons");
        if (!r_is_objc_ptr(items)) items = gl_dict_get(group, "snapshots");
        if (!r_is_objc_ptr(animator) || !r_is_objc_ptr(items)) continue;

        // One instantaneous push at a time per group: a shake storm
        // replaces the previous push instead of stacking behaviors.
        gl_remove_push_behaviors(animator);
        uint64_t obj = r_msg2(pushCls, "alloc", 0, 0, 0, 0);
        uint64_t push = r_is_objc_ptr(obj)
            ? r_msg2_main(obj, "initWithItems:mode:", items, 1, 0, 0)
            : 0;
        if (!r_is_objc_ptr(push)) continue;
        gl_set_double(push, "setAngle:", angle);
        gl_set_double(push, "setMagnitude:", force);
        r_msg2_main(animator, "addBehavior:", push, 0, 0, 0);
        gl_set_bool(push, "setActive:", true);
        gl_release(push);
        pulses++;
        itemsTotal += (int)gl_array_count(items);
    }
    printf("[GRAVITY] diag pulse force=%.2f angle=%.2f groups=%d items=%d\n",
           force, angle, pulses, itemsTotal);
    return pulses > 0;
}

bool gravitylite_explosion_in_session(double force)
{
    double angle = ((double)arc4random_uniform(62832) / 10000.0);
    bool ok = gravitylite_pulse_in_session(force, angle);
    if (ok) printf("[GRAVITY] Shake pulse applied (explosion).\n");
    return ok;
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
    // Throttled tilt diag: in a virtual environment the motion vector
    // may be absent or bogus (icons piling in a corner instead of
    // falling). The first sends and every 100th prove which angle /
    // magnitude the feed actually installed, per group count.
    static int s_tilt_sends = 0;
    if (++s_tilt_sends <= 3 || s_tilt_sends % 100 == 0) {
        printf("[GRAVITY] diag tilt send #%d angle=%.2f magnitude=%.2f groups=%d\n",
               s_tilt_sends, angle, magnitude, count);
    }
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

// In-place slider update: elasticity/friction/resistance/angular/
// rotation on the running item behaviors, base magnitude on the
// gravity behaviors (the tilt feed keeps overriding magnitude/angle
// at its budgeted rate). No re-capture, icons keep falling. Dock or
// widget composition changes cannot be done in place and return
// false so Settings falls back to a full re-apply.
bool gravitylite_update_config_in_session(GravityLiteConfig config)
{
    if (!(config.magnitude > 0.0)) config.magnitude = 1.0;
    if (!(config.bounce >= 0.0)) config.bounce = 0.0;
    if (config.bounce > 1.0) config.bounce = 1.0;
    if (!(config.friction >= 0.0)) config.friction = 0.0;
    if (config.friction > 1.0) config.friction = 1.0;
    if (!(config.resistance >= 0.0)) config.resistance = 0.0;
    if (!(config.angularResistance >= 0.0)) config.angularResistance = 0.0;

    uint64_t ctrl = gl_icon_controller_quick();
    uint64_t state = r_is_objc_ptr(ctrl) ? gl_get_state(ctrl) : 0;
    if (!r_is_objc_ptr(state)) {
        printf("[GRAVITY] diag update-config: no state; full re-apply needed\n");
        return false;
    }
    uint64_t groups = gl_dict_get(state, "groups");
    uint64_t count = gl_array_count(groups);
    if (count == 0 || count > 64) return false;

    bool hasDock = false;
    for (uint64_t i = 0; i < count; i++) {
        double dockValue = 0;
        gl_get_double(gl_dict_get(gl_array_object(groups, i), "isDock"),
                      "doubleValue", &dockValue);
        if (dockValue > 0.5) hasDock = true;
    }
    if (hasDock != config.includeDock &&
        !(s_dock_omitted && config.includeDock && !hasDock)) {
        printf("[GRAVITY] diag update-config: dock composition changed (has=%d want=%d); full re-apply needed\n",
               hasDock ? 1 : 0, config.includeDock ? 1 : 0);
        return false;
    }

    int updated = 0;
    double readElasticity = -1, readMagnitude = -1;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t group = gl_array_object(groups, i);
        uint64_t itemBehavior = gl_dict_get(group, "itemBehavior");
        uint64_t widgetBehavior = gl_dict_get(group, "widgetBehavior");
        uint64_t gravity = gl_dict_get(group, "gravity");
        if (r_is_objc_ptr(itemBehavior)) {
            gl_set_double(itemBehavior, "setElasticity:", config.bounce);
            gl_set_double(itemBehavior, "setFriction:", config.friction);
            gl_set_double(itemBehavior, "setResistance:",
                          fmin(config.resistance, 0.25));
            gl_set_double(itemBehavior, "setAngularResistance:",
                          config.angularResistance);
            gl_set_bool(itemBehavior, "setAllowsRotation:",
                        config.allowsRotation);
            gl_get_double(itemBehavior, "elasticity", &readElasticity);
            updated++;
        }
        if (r_is_objc_ptr(widgetBehavior)) {
            gl_set_double(widgetBehavior, "setElasticity:", config.bounce);
            gl_set_double(widgetBehavior, "setFriction:",
                          fmin(0.75, config.friction + 0.25));
            gl_set_double(widgetBehavior, "setResistance:",
                          fmin(0.4, fmin(config.resistance, 0.25) + 0.15));
            gl_set_bool(widgetBehavior, "setAllowsRotation:", false);
        }
        if (r_is_objc_ptr(gravity)) {
            gl_set_double(gravity, "setMagnitude:", config.magnitude);
            gl_get_double(gravity, "magnitude", &readMagnitude);
        }
    }
    printf("[GRAVITY] diag update-config groups=%d/%llu magnitude=%.2f(read %.2f) bounce=%.2f(read %.2f) friction=%.2f resistance=%.2f angular=%.2f\n",
           updated, (unsigned long long)count, config.magnitude,
           readMagnitude, config.bounce, readElasticity, config.friction,
           config.resistance, config.angularResistance);
    return updated > 0;
}

// The list Gravity should be attached to right now: the open
// folder's list, else the current root page. 27.0.1 declared:
// SBHIconManager.hasOpenFolder/_currentFolderController/
// currentRootIconList, SBFolderController.currentIconListView,
// SBRootFolderController.currentIconListView (via SBFolderController).
static uint64_t gl_desired_home_list(uint64_t ctrl, uint64_t mgr,
                                     bool *folderOpenOut)
{
    bool folderOpen = gl_get_bool(mgr, "hasOpenFolder") ||
                      gl_get_bool(ctrl, "hasOpenFolder");
    if (folderOpenOut) *folderOpenOut = folderOpen;
    if (folderOpen) {
        uint64_t folderFC = gl_safe_msg(mgr, "_currentFolderController", 0, 0, 0, 0);
        if (!r_is_objc_ptr(folderFC))
            folderFC = gl_safe_msg(ctrl, "_currentFolderController", 0, 0, 0, 0);
        uint64_t list = gl_safe_msg(folderFC, "currentIconListView", 0, 0, 0, 0);
        // Folder open but its list unreachable: unknown, not "root
        // page" -- returning the root list here would re-apply in a
        // loop against a folder capture that is actually correct.
        return r_is_objc_ptr(list) ? list : 0;
    }
    uint64_t list = gl_safe_msg(mgr, "currentRootIconList", 0, 0, 0, 0);
    if (!r_is_objc_ptr(list)) {
        uint64_t rootFC = gl_root_folder_controller(ctrl, mgr);
        list = gl_safe_msg(rootFC, "currentIconListView", 0, 0, 0, 0);
    }
    return list;
}

// Transition watchdog. No code runs inside SpringBoard between
// RemoteCall sessions, so transitions (page swipe, folder open/
// close, rotation/resize, editing/jiggle, drag) cannot be observed
// at the moment they happen; instead the existing motion feed calls
// this at a low rate (Settings gates it to ~1/1.5s, inside the tilt
// budget, never per-frame) and every dangerous transition is
// answered the same safe way: full restore first, then re-apply
// against the new layout -- never a half-moved group left behind.
// Benign drift SpringBoard causes itself (clipsToBounds reset,
// allowsReordering turned back on, snapshot alpha reset) is repaired
// in place. Page/folder/bounds mismatches need two consecutive
// probes so a mid-scroll/mid-rotation sample cannot trigger a
// re-capture of a transient layout; editing, behavior loss, purged
// list, item-parent loss and Dock composition act immediately.
int gravitylite_healthcheck_in_session(GravityLiteConfig config)
{
    static double lastReapplyAt = 0;
    static int mismatchStreak = 0;
    static int lastLoggedReason = -1;

    uint64_t ctrl = gl_icon_controller_quick();
    if (!r_is_objc_ptr(ctrl)) {
        printf("[GRAVITY] diag watchdog: controller missing\n");
        return GL_HEALTH_UNSAFE;
    }
    uint64_t mgr = gl_icon_manager(ctrl);
    uint64_t state = gl_get_state(ctrl);

    if (!r_is_objc_ptr(state)) {
        if (!s_pending_reapply) return GL_HEALTH_NO_STATE;
        if (gl_get_bool(mgr, "isEditing") ||
            gl_library_or_today_visible(mgr)) {
            if (lastLoggedReason != 100) {
                printf("[GRAVITY] diag watchdog: still editing or library visible, re-apply pending\n");
                lastLoggedReason = 100;
            }
            return GL_HEALTH_STOPPED_EDITING;
        }
        double now = gl_now_seconds();
        if (now - lastReapplyAt < 2.0) return GL_HEALTH_STOPPED_EDITING;
        if (++s_pending_attempts > 5) {
            printf("[GRAVITY] diag watchdog: pending re-apply gave up after 5 attempts\n");
            s_pending_reapply = false;
            s_pending_attempts = 0;
            return GL_HEALTH_UNSAFE;
        }
        lastReapplyAt = now;
        printf("[GRAVITY] diag watchdog: editing/library ended, re-applying (attempt %d/5)\n",
               s_pending_attempts);
        bool ok = gravitylite_apply_in_session(config);
        lastLoggedReason = -1;
        if (ok) s_pending_attempts = 0;
        else s_pending_reapply = true;
        return ok ? GL_HEALTH_REAPPLIED : GL_HEALTH_UNSAFE;
    }

    bool folderOpen = false;
    uint64_t desired = gl_desired_home_list(ctrl, mgr, &folderOpen);
    uint64_t groups = gl_dict_get(state, "groups");
    uint64_t count = gl_array_count(groups);
    if (count == 0 || count > 64) {
        printf("[GRAVITY] diag watchdog: state with %llu group(s); restoring\n",
               (unsigned long long)count);
        gravitylite_stop_in_session();
        s_pending_reapply = true;
        return GL_HEALTH_UNSAFE;
    }

    // Editing/jiggle/drag: restore immediately, re-apply after.
    bool editing = gl_get_bool(mgr, "isEditing");
    uint64_t homeList = 0;
    bool hasDock = false;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t group = gl_array_object(groups, i);
        uint64_t listView = gl_dict_get(group, "listView");
        double dockValue = 0;
        gl_get_double(gl_dict_get(group, "isDock"), "doubleValue", &dockValue);
        if (dockValue > 0.5) hasDock = true;
        else if (!homeList) homeList = listView;
        if (gl_get_bool(listView, "isEditing")) editing = true;
    }
    if (!homeList && count > 0)
        homeList = gl_dict_get(gl_array_object(groups, 0), "listView");
    // App Library / Today presented: the captured home list is
    // occluded and its icon views may be purged/reused under the
    // animator. desired-list comparison cannot see this (the home
    // page does not change), which is how pod icons ended up under
    // physics (sim S10). Restore now, re-apply when it closes.
    if (!editing && gl_library_or_today_visible(mgr)) {
        printf("[GRAVITY] diag watchdog transition=library folderOpen=%d: restoring, re-apply pending\n",
               folderOpen ? 1 : 0);
        gravitylite_stop_in_session();
        s_pending_reapply = true;
        s_pending_attempts = 0;
        mismatchStreak = 0;
        lastLoggedReason = -1;
        return GL_HEALTH_STOPPED_EDITING;
    }
    if (editing) {
        printf("[GRAVITY] diag watchdog transition=editing folderOpen=%d: restoring, re-apply pending\n",
               folderOpen ? 1 : 0);
        gravitylite_stop_in_session();
        s_pending_reapply = true;
        s_pending_attempts = 0;
        mismatchStreak = 0;
        lastLoggedReason = -1;
        return GL_HEALTH_STOPPED_EDITING;
    }

    // Mid page-scroll: defer judgment until it settles.
    uint64_t rootFC = gl_root_folder_controller(ctrl, mgr);
    if (gl_get_bool(rootFC, "isScrolling") ||
        gl_get_bool(rootFC, "isScrollTracking")) {
        if (lastLoggedReason != 101) {
            printf("[GRAVITY] diag watchdog: page scrolling, deferring\n");
            lastLoggedReason = 101;
        }
        return GL_HEALTH_OK;
    }

    enum {
        R_PAGE_OR_FOLDER = 1, R_BOUNDS = 2, R_BEHAVIORS = 4,
        R_PARENT = 8, R_PURGED = 16, R_DOCK = 32,
    };
    int reasons = 0, repairs = 0;
    if (r_is_objc_ptr(desired) && r_is_objc_ptr(homeList) &&
        desired != homeList) {
        reasons |= R_PAGE_OR_FOLDER;
    }
    if (hasDock != config.includeDock &&
        !(s_dock_omitted && config.includeDock && !hasDock)) {
        reasons |= R_DOCK;
    }

    for (uint64_t i = 0; i < count; i++) {
        uint64_t group = gl_array_object(groups, i);
        uint64_t listView = gl_dict_get(group, "listView");
        uint64_t animator = gl_dict_get(group, "animator");
        uint64_t items = gl_dict_get(group, "items");
        if (!r_is_objc_ptr(items)) items = gl_dict_get(group, "icons");
        double modeValue = -1;
        gl_get_double(gl_dict_get(group, "mode"), "doubleValue", &modeValue);
        bool isLive = modeValue > 0.5;

        if (!r_is_objc_ptr(listView) || gl_get_bool(listView, "isPurged") ||
            !r_is_objc_ptr(gl_view_window(listView))) {
            // A list with no window can also mean an app is in front
            // and the Home Screen is merely occluded; only a purged
            // list or a desired-list change proves it is gone.
            if (gl_get_bool(listView, "isPurged")) reasons |= R_PURGED;
        }
        GL_CGRect storedBounds = {0}, nowBounds = {0};
        if (gl_rect_from_value(gl_dict_get(group, "listBounds"), &storedBounds) &&
            gl_rect_valid(storedBounds) &&
            gl_get_rect(listView, "bounds", &nowBounds) &&
            gl_rect_valid(nowBounds) &&
            (fabs(nowBounds.w - storedBounds.w) > 1.0 ||
             fabs(nowBounds.h - storedBounds.h) > 1.0)) {
            reasons |= R_BOUNDS;
        }
        uint64_t expectedBehaviors =
            r_is_objc_ptr(gl_dict_get(group, "widgetBehavior")) ? 4 : 3;
        uint64_t behaviorCount =
            gl_array_count(gl_safe_msg(animator, "behaviors", 0, 0, 0, 0));
        if (!r_is_objc_ptr(animator) || behaviorCount < expectedBehaviors) {
            reasons |= R_BEHAVIORS;
        }
        // Geometry drift: an item whose size no longer matches its
        // captured original was enlarged by the animator contract
        // failing. That is not a transition to re-apply through --
        // re-applying the same form would reproduce it. Restore and
        // stop, no pending re-apply.
        {
            uint64_t originalFrames = gl_dict_get(group, "originalFrames");
            uint64_t gn = gl_array_count(items);
            if (gn > 8) gn = 8;
            for (uint64_t j = 0; j < gn; j++) {
                GL_CGRect now = {0}, orig = {0};
                if (gl_get_rect(gl_array_object(items, j), "frame", &now) &&
                    gl_rect_from_value(gl_array_object(originalFrames, j),
                                       &orig) &&
                    gl_rect_valid(orig) &&
                    (fabs(now.w - orig.w) > 3.0 ||
                     fabs(now.h - orig.h) > 3.0)) {
                    printf("[GRAVITY] diag watchdog geometry drift item %llu frame %.0fx%.0f original %.0fx%.0f: restoring, not re-applying\n",
                           (unsigned long long)j, now.w, now.h,
                           orig.w, orig.h);
                    gravitylite_stop_in_session();
                    s_pending_reapply = false;
                    mismatchStreak = 0;
                    lastLoggedReason = -1;
                    return GL_HEALTH_UNSAFE;
                }
            }
        }
        if (isLive) {
            if (gl_get_bool(listView, "allowsReordering")) {
                gl_set_bool(listView, "setAllowsReordering:", false);
                repairs++;
            }
            // Parents of ALL items (cached invocation, ~1 round trip
            // each): a transition that moved items out of the list
            // breaks restore-by-layout, and sampling only the first
            // 8 missed reuse of the rest.
            uint64_t n = gl_array_count(items);
            if (n > 256) n = 256;
            for (uint64_t j = 0; j < n; j++) {
                uint64_t item = gl_array_object(items, j);
                if (r_is_objc_ptr(item) &&
                    gl_safe_msg(item, "superview", 0, 0, 0, 0) != listView) {
                    reasons |= R_PARENT;
                    break;
                }
            }
            // iconContentScale drift, rotating 4-item sample per tick
            // (a double read is a slow struct-return invocation; all
            // items every tick would dominate the watchdog budget,
            // sim S11). Drift means SpringBoard changed the item's
            // context scale under pauseLayout: restore, do not
            // re-apply the same form.
            {
                static uint64_t s_scaleCursor = 0;
                uint64_t originalScales =
                    gl_dict_get(group, "originalContentScales");
                uint64_t sn = gl_array_count(originalScales);
                if (sn > n) sn = n;
                for (uint64_t k = 0; k < 4 && sn > 0; k++) {
                    uint64_t j = (s_scaleCursor + k) % sn;
                    double nowScale = -1, origScale = -1;
                    if (gl_get_double(gl_array_object(items, j),
                                      "iconContentScale", &nowScale) &&
                        gl_get_double(gl_array_object(originalScales, j),
                                      "doubleValue", &origScale) &&
                        origScale > 0 && fabs(nowScale - origScale) > 0.05) {
                        printf("[GRAVITY] diag watchdog content-scale drift item %llu iconContentScale=%.3f original=%.3f: restoring, not re-applying\n",
                               (unsigned long long)j, nowScale, origScale);
                        gravitylite_stop_in_session();
                        s_pending_reapply = false;
                        mismatchStreak = 0;
                        lastLoggedReason = -1;
                        return GL_HEALTH_UNSAFE;
                    }
                }
                s_scaleCursor += 4;
            }
            uint64_t clipViews = gl_dict_get(group, "clipViews");
            uint64_t cn = gl_array_count(clipViews);
            if (cn > 8) cn = 8;
            for (uint64_t j = 0; j < cn; j++) {
                uint64_t v = gl_array_object(clipViews, j);
                if (r_is_objc_ptr(v) && gl_get_bool(v, "clipsToBounds")) {
                    gl_set_bool(v, "setClipsToBounds:", false);
                    repairs++;
                }
            }
        } else {
            double alpha = 1.0;
            if (r_is_objc_ptr(gl_dict_get(group, "originalAlpha")) &&
                gl_get_double(listView, "alpha", &alpha) && alpha > 0.01) {
                gl_set_double(listView, "setAlpha:", 0.0);
                repairs++;
            }
        }
    }
    if (repairs > 0) {
        printf("[GRAVITY] diag watchdog repairs=%d (clips/reordering/alpha re-asserted)\n",
               repairs);
    }
    if (reasons == 0) {
        mismatchStreak = 0;
        lastLoggedReason = -1;
        return GL_HEALTH_OK;
    }

    bool immediate = (reasons & (R_BEHAVIORS | R_PARENT | R_PURGED | R_DOCK)) != 0;
    mismatchStreak++;
    if (!immediate && mismatchStreak < 2) {
        printf("[GRAVITY] diag watchdog mismatch reasons=0x%x folderOpen=%d streak=%d (debounce)\n",
               reasons, folderOpen ? 1 : 0, mismatchStreak);
        return GL_HEALTH_OK;
    }
    double now = gl_now_seconds();
    if (now - lastReapplyAt < 4.0) {
        printf("[GRAVITY] diag watchdog mismatch reasons=0x%x throttled (last re-apply %.1fs ago)\n",
               reasons, now - lastReapplyAt);
        return GL_HEALTH_OK;
    }
    lastReapplyAt = now;
    mismatchStreak = 0;
    printf("[GRAVITY] diag watchdog transition reasons=0x%x folderOpen=%d desired=0x%llx captured=0x%llx: restore + re-apply\n",
           reasons, folderOpen ? 1 : 0, (unsigned long long)desired,
           (unsigned long long)homeList);
    // gravitylite_apply_in_session stops/restores first, so the
    // transition never leaves a half-applied group behind.
    bool ok = gravitylite_apply_in_session(config);
    if (!ok) s_pending_reapply = true;
    lastLoggedReason = -1;
    return ok ? GL_HEALTH_REAPPLIED : GL_HEALTH_UNSAFE;
}

void gravitylite_forget_remote_state(void)
{
    printf("[GRAVITY] diag forget remote state (lock/session drop); physics state stays in SpringBoard for reacquire\n");
    __atomic_store_n(&s_gravity_ptr_count, 0, __ATOMIC_SEQ_CST);
    memset(s_gravity_ptrs, 0, sizeof(s_gravity_ptrs));
}
