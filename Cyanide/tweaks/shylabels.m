//
//  shylabels.m
//  Cyanide
//
//  See shylabels.h. Clean reimplementation of NoisyFlake's ShyLabels for
//  Cyanide's RemoteCall model; no upstream code is copied.
//
//  MIT License
//  Copyright (c) NoisyFlake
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
//    SBIconController.sharedInstance -> iconManager (SBHIconManager)
//      -> rootFolderController -> rootFolderView (SBRootFolderView :
//         SBFolderView) -> scrollView -> panGestureRecognizer
//    SBIconView iconLabelAlpha / setIconLabelAlpha: (SpringBoardHome)
//  Icon views are collected from every SBIconListView in the windows
//  (plus the Dock list view when configured), the same walk themer uses.
//

#import "shylabels.h"
#import "remote_objc.h"
#import "sb_walk.h"
#import "../LogTextView.h"
#import "../TaskRop/RemoteCall.h"

#import <math.h>
#import <stdio.h>
#import <string.h>

#define SL_VIEW_CAP 1024
#define SL_LIST_CAP 64
#define SL_FADE_STEPS 4
#define SL_REPAIR_INTERVAL 30.0

// ---------------------------------------------------------------------------
// Small remote helpers (same shapes as lockglyph / themer / fastlockx_lite)
// ---------------------------------------------------------------------------

static uint64_t sl_state_owner(void)
{
    uint64_t appCls = r_class("UIApplication");
    if (!r_is_objc_ptr(appCls)) return 0;
    uint64_t app = r_msg2_main(appCls, "sharedApplication", 0, 0, 0, 0);
    return r_is_objc_ptr(app) ? app : 0;
}

static uint64_t sl_assoc_get(uint64_t owner, const char *keyName)
{
    uint64_t key = r_sel(keyName);
    if (!r_is_objc_ptr(owner) || !key) return 0;
    uint64_t value = r_dlsym_call(R_TIMEOUT, "objc_getAssociatedObject",
                                  owner, key, 0, 0, 0, 0, 0, 0);
    return r_is_objc_ptr(value) ? value : 0;
}

static void sl_assoc_set(uint64_t owner, const char *keyName, uint64_t value)
{
    uint64_t key = r_sel(keyName);
    if (!r_is_objc_ptr(owner) || !key) return;
    r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject",
                 owner, key, value, 1 /* RETAIN_NONATOMIC */, 0, 0, 0, 0);
}

static uint64_t sl_dict_get(uint64_t dict, const char *keyName)
{
    if (!r_is_objc_ptr(dict)) return 0;
    uint64_t key = r_nsstr_retained(keyName);
    if (!r_is_objc_ptr(key)) return 0;
    uint64_t value = r_msg2_main(dict, "objectForKey:", key, 0, 0, 0);
    r_msg2(key, "release", 0, 0, 0, 0);
    return r_is_objc_ptr(value) ? value : 0;
}

static void sl_dict_set(uint64_t dict, const char *keyName, uint64_t value)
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
} SLArg;

// Retained (+1) NSInvocation of selName on target with args copied in at
// index 2... Caller releases. Returns 0 when the target does not respond.
static uint64_t sl_invocation(uint64_t target, const char *selName,
                              const SLArg *args, int argCount)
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
static uint64_t sl_remote_array(const uint64_t *items, int count)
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

static void sl_array_add(uint64_t array, uint64_t item)
{
    if (r_is_objc_ptr(array) && r_is_objc_ptr(item)) {
        r_msg2_main(array, "addObject:", item, 0, 0, 0);
    }
}

// A frozen program: an array of invocations plus one invocation that runs
// them all ([array makeObjectsPerformSelector:@selector(invoke)]).
// Both outputs are retained (+1); caller releases after publishing.
static bool sl_make_program(uint64_t *outArray, uint64_t *outProgramInv)
{
    *outArray = sl_remote_array(NULL, 0);
    *outProgramInv = 0;
    if (!r_is_objc_ptr(*outArray)) return false;
    uint64_t invokeSel = r_sel("invoke");
    if (!invokeSel) return false;
    SLArg arg = { &invokeSel, sizeof(invokeSel) };
    *outProgramInv = sl_invocation(*outArray, "makeObjectsPerformSelector:",
                                   &arg, 1);
    return r_is_objc_ptr(*outProgramInv);
}

// Append "[invocation performSelector:@selector(invoke) withObject:nil
// afterDelay:delay]" to a program array.
static bool sl_program_add_delayed_invoke(uint64_t program, uint64_t invocation,
                                          double delay)
{
    uint64_t invokeSel = r_sel("invoke");
    uint64_t nilObject = 0;
    if (!invokeSel || !r_is_objc_ptr(invocation)) return false;
    SLArg args[] = {
        { &invokeSel, sizeof(invokeSel) },
        { &nilObject, sizeof(nilObject) },
        { &delay, sizeof(delay) },
    };
    uint64_t sched = sl_invocation(invocation,
                                   "performSelector:withObject:afterDelay:",
                                   args, 3);
    if (!r_is_objc_ptr(sched)) return false;
    sl_array_add(program, sched);
    r_msg2_main(sched, "release", 0, 0, 0, 0);
    return true;
}

// Append "[NSObject cancelPreviousPerformRequestsWithTarget:invocation
// selector:@selector(invoke) object:nil]" to a program array.
static bool sl_program_add_cancel_delayed(uint64_t program, uint64_t invocation)
{
    uint64_t nsObject = r_class("NSObject");
    uint64_t invokeSel = r_sel("invoke");
    uint64_t nilObject = 0;
    if (!r_is_objc_ptr(nsObject) || !invokeSel ||
        !r_is_objc_ptr(invocation)) {
        return false;
    }
    SLArg args[] = {
        { &invocation, sizeof(invocation) },
        { &invokeSel, sizeof(invokeSel) },
        { &nilObject, sizeof(nilObject) },
    };
    uint64_t cancel = sl_invocation(
        nsObject, "cancelPreviousPerformRequestsWithTarget:selector:object:",
        args, 3);
    if (!r_is_objc_ptr(cancel)) return false;
    sl_array_add(program, cancel);
    r_msg2_main(cancel, "release", 0, 0, 0, 0);
    return true;
}

static void sl_cancel_delayed_now(uint64_t invocation)
{
    uint64_t nsObject = r_class("NSObject");
    uint64_t invokeSel = r_sel("invoke");
    if (!r_is_objc_ptr(nsObject) || !invokeSel ||
        !r_is_objc_ptr(invocation) ||
        !r_responds(nsObject,
                    "cancelPreviousPerformRequestsWithTarget:selector:object:")) {
        return;
    }
    r_msg2_main(nsObject,
                "cancelPreviousPerformRequestsWithTarget:selector:object:",
                invocation, invokeSel, 0, 0);
}

static uint64_t sl_number_double(double value)
{
    uint64_t numberCls = r_class("NSNumber");
    if (!r_is_objc_ptr(numberCls)) return 0;
    return r_msg2_main_raw(numberCls, "numberWithDouble:",
                           &value, sizeof(value),
                           NULL, 0, NULL, 0, NULL, 0);
}

static double sl_read_double(uint64_t obj, const char *selName, double fallback)
{
    if (!r_is_objc_ptr(obj) || !r_responds(obj, selName)) return fallback;
    double value = fallback;
    if (!r_msg2_main_struct_ret(obj, selName, &value, sizeof(value),
                                NULL, 0, NULL, 0, NULL, 0, NULL, 0)) {
        return fallback;
    }
    return isfinite(value) ? value : fallback;
}

// ---------------------------------------------------------------------------
// Reaching the home screen
// ---------------------------------------------------------------------------

static uint64_t sl_msg0_main(uint64_t obj, const char *selName)
{
    if (!r_is_objc_ptr(obj) || !r_responds(obj, selName)) return 0;
    uint64_t value = r_msg2_main(obj, selName, 0, 0, 0, 0);
    return r_is_objc_ptr(value) ? value : 0;
}

static uint64_t sl_icon_manager(void)
{
    uint64_t controllerCls = r_class("SBIconController");
    uint64_t controller = r_is_objc_ptr(controllerCls)
        ? sl_msg0_main(controllerCls, "sharedInstance") : 0;
    return sl_msg0_main(controller, "iconManager");
}

// Home-screen paging scroll view's pan recognizer, or 0. Diag-logged so a
// vphone test discriminates which link of the chain broke.
static uint64_t sl_home_pan_recognizer(void)
{
    uint64_t manager = sl_icon_manager();
    uint64_t rootFolder = sl_msg0_main(manager, "rootFolderController");
    uint64_t rootView = sl_msg0_main(rootFolder, "rootFolderView");
    if (!rootView) rootView = sl_msg0_main(rootFolder, "view");
    uint64_t scrollView = sl_msg0_main(rootView, "scrollView");
    uint64_t pan = sl_msg0_main(scrollView, "panGestureRecognizer");
    printf("[SHYLABELS] diag: manager=0x%llx rootFolder=0x%llx "
           "rootView=0x%llx scrollView=0x%llx pan=0x%llx\n",
           (unsigned long long)manager, (unsigned long long)rootFolder,
           (unsigned long long)rootView, (unsigned long long)scrollView,
           (unsigned long long)pan);
    return pan;
}

// Collect SBIconViews from every SBIconListView in the windows. Dock
// views are included only when includeDock; isDock (parallel to out,
// may be NULL) marks views from the Dock list view.
static int sl_collect_icon_views(bool includeDock, uint64_t *out,
                                 bool *isDock, int cap)
{
    uint64_t listCls = r_class("SBIconListView");
    uint64_t iconViewCls = r_class("SBIconView");
    if (!r_is_objc_ptr(listCls) || !r_is_objc_ptr(iconViewCls)) return 0;

    uint64_t manager = sl_icon_manager();
    uint64_t dockList = sl_msg0_main(manager, "dockListView");

    uint64_t lists[SL_LIST_CAP] = {0};
    int listCount = sb_collect_views_in_windows_main(listCls, lists,
                                                     SL_LIST_CAP);
    bool dockSeen = false;
    for (int i = 0; i < listCount; i++) {
        if (dockList && lists[i] == dockList) dockSeen = true;
    }
    if (dockList && !dockSeen && listCount < SL_LIST_CAP) {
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
    printf("[SHYLABELS] diag: lists=%d dockList=0x%llx iconViews=%d\n",
           listCount, (unsigned long long)dockList, count);
    return count;
}

// ---------------------------------------------------------------------------
// Stop / apply
// ---------------------------------------------------------------------------

static bool sl_stop_locked(void)
{
    uint64_t owner = sl_state_owner();
    uint64_t state = owner ? sl_assoc_get(owner, "cyanideShyLabelsState") : 0;
    if (!state) return true;

    uint64_t pan = sl_dict_get(state, "pan");
    uint64_t showInv = sl_dict_get(state, "showInv");
    if (r_is_objc_ptr(pan) && r_is_objc_ptr(showInv) &&
        r_responds(pan, "removeTarget:action:")) {
        r_msg2_main(pan, "removeTarget:action:", showInv, r_sel("invoke"),
                    0, 0);
    }
    uint64_t hideInv = sl_dict_get(state, "hideInv");
    if (r_is_objc_ptr(hideInv)) sl_cancel_delayed_now(hideInv);
    uint64_t hideSteps = sl_dict_get(state, "hideStepInvs");
    if (r_is_objc_ptr(hideSteps)) {
        uint64_t n = r_msg2_main(hideSteps, "count", 0, 0, 0, 0);
        for (uint64_t i = 0; i < n && i < 64; i++) {
            uint64_t step = r_msg2_main(hideSteps, "objectAtIndex:", i,
                                        0, 0, 0);
            if (r_is_objc_ptr(step)) sl_cancel_delayed_now(step);
        }
    }
    uint64_t timer = sl_dict_get(state, "timer");
    if (r_is_objc_ptr(timer) && r_responds(timer, "invalidate")) {
        r_msg2_main(timer, "invalidate", 0, 0, 0, 0);
    }
    uint64_t observers = sl_dict_get(state, "observers");
    uint64_t centerCls = r_class("NSNotificationCenter");
    uint64_t center = r_is_objc_ptr(centerCls)
        ? sl_msg0_main(centerCls, "defaultCenter") : 0;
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
    // Restore every saved label alpha (complete restoration).
    uint64_t views = sl_dict_get(state, "views");
    uint64_t alphas = sl_dict_get(state, "origAlphas");
    if (r_is_objc_ptr(views) && r_is_objc_ptr(alphas)) {
        uint64_t n = r_msg2_main(views, "count", 0, 0, 0, 0);
        uint64_t m = r_msg2_main(alphas, "count", 0, 0, 0, 0);
        if (m < n) n = m;
        for (uint64_t i = 0; i < n && i < SL_VIEW_CAP; i++) {
            uint64_t view = r_msg2_main(views, "objectAtIndex:", i, 0, 0, 0);
            uint64_t saved = r_msg2_main(alphas, "objectAtIndex:", i,
                                         0, 0, 0);
            if (!r_is_objc_ptr(view) || !r_is_objc_ptr(saved)) continue;
            double alpha = sl_read_double(saved, "doubleValue", 1.0);
            if (r_responds(view, "setIconLabelAlpha:")) {
                r_msg2_main_raw(view, "setIconLabelAlpha:",
                                &alpha, sizeof(alpha),
                                NULL, 0, NULL, 0, NULL, 0);
            }
        }
    }
    sl_assoc_set(owner, "cyanideShyLabelsState", 0);
    return true;
}

bool shylabels_stop_in_session(void)
{
    bool ok = sl_stop_locked();
    log_user("[SHYLABELS] stopped; label alphas restored.\n");
    return ok;
}

void shylabels_forget_remote_state(void)
{
    // State lives in SpringBoard; nothing app-side to forget.
}

bool shylabels_apply_in_session(ShyLabelsConfig config)
{
    double hideDelay = (config.hideDelay > 0 && isfinite(config.hideDelay))
        ? config.hideDelay : 1.0;
    if (hideDelay > 30) hideDelay = 30;
    double fade = config.fadeDuration < 0 ? 0.25 : config.fadeDuration;
    if (!isfinite(fade) || fade > 2) fade = fade > 2 ? 2 : 0.25;
    int fadeSteps = fade > 0.01 ? SL_FADE_STEPS : 1;

    uint64_t pan = sl_home_pan_recognizer();
    if (!pan || !r_responds(pan, "addTarget:action:")) {
        log_user("[SHYLABELS] Home-screen scroll pan recognizer not found; "
                 "nothing changed.\n");
        return false;
    }

    static uint64_t views[SL_VIEW_CAP];
    int viewCount = sl_collect_icon_views(config.applyToDock, views, NULL,
                                          SL_VIEW_CAP);
    if (viewCount == 0) {
        log_user("[SHYLABELS] No icon views collected; nothing changed.\n");
        return false;
    }
    if (!r_responds(views[0], "setIconLabelAlpha:") ||
        !r_responds(views[0], "iconLabelAlpha")) {
        log_user("[SHYLABELS] SBIconView iconLabelAlpha missing; "
                 "nothing changed.\n");
        return false;
    }

    // Restore any previous install before capturing originals, so saved
    // alphas are the stock ones, never our own hidden state.
    sl_stop_locked();

    static double origAlphas[SL_VIEW_CAP];
    int origZero = 0;
    for (int i = 0; i < viewCount; i++) {
        double alpha = sl_read_double(views[i], "iconLabelAlpha", 1.0);
        if (alpha < 0) alpha = 0;
        if (alpha > 1) alpha = 1;
        origAlphas[i] = alpha;
        if (alpha == 0) origZero++;
    }
    if (origZero == viewCount) {
        printf("[SHYLABELS] diag: all %d labels already alpha 0 "
               "(Hide Labels holding?); shy show would restore 0\n",
               viewCount);
    }

    // Fade-out step programs: step s sets alpha orig*(1-(s+1)/steps).
    uint64_t hideStepArrays[SL_FADE_STEPS] = {0};
    uint64_t hideStepInvs[SL_FADE_STEPS] = {0};
    uint64_t hideArray = 0, hideInv = 0;
    uint64_t showArray = 0, showInv = 0;
    for (int s = 0; s < fadeSteps; s++) {
        if (!sl_make_program(&hideStepArrays[s], &hideStepInvs[s])) {
            log_user("[SHYLABELS] Could not build fade program; "
                     "nothing changed.\n");
            goto fail;
        }
        double fraction = 1.0 - (double)(s + 1) / (double)fadeSteps;
        for (int i = 0; i < viewCount; i++) {
            double alpha = origAlphas[i] * fraction;
            SLArg arg = { &alpha, sizeof(alpha) };
            uint64_t inv = sl_invocation(views[i], "setIconLabelAlpha:",
                                         &arg, 1);
            if (r_is_objc_ptr(inv)) {
                sl_array_add(hideStepArrays[s], inv);
                r_msg2_main(inv, "release", 0, 0, 0, 0);
            }
        }
    }

    // Hide program: run step 0 now, schedule the rest across the fade.
    if (!sl_make_program(&hideArray, &hideInv)) goto fail;
    {
        uint64_t first = sl_invocation(hideStepInvs[0], "invoke", NULL, 0);
        if (r_is_objc_ptr(first)) {
            sl_array_add(hideArray, first);
            r_msg2_main(first, "release", 0, 0, 0, 0);
        }
        for (int s = 1; s < fadeSteps; s++) {
            double at = fade * (double)s / (double)fadeSteps;
            sl_program_add_delayed_invoke(hideArray, hideStepInvs[s], at);
        }
    }

    // Show program (pan target): cancel any pending hide, restore alphas
    // instantly (a ramp would flicker on repeated pan-changed events),
    // then schedule the fade-out hideDelay after this last movement.
    if (!sl_make_program(&showArray, &showInv)) goto fail;
    sl_program_add_cancel_delayed(showArray, hideInv);
    for (int s = 0; s < fadeSteps; s++) {
        sl_program_add_cancel_delayed(showArray, hideStepInvs[s]);
    }
    for (int i = 0; i < viewCount; i++) {
        double alpha = origAlphas[i];
        SLArg arg = { &alpha, sizeof(alpha) };
        uint64_t inv = sl_invocation(views[i], "setIconLabelAlpha:",
                                     &arg, 1);
        if (r_is_objc_ptr(inv)) {
            sl_array_add(showArray, inv);
            r_msg2_main(inv, "release", 0, 0, 0, 0);
        }
    }
    if (!sl_program_add_delayed_invoke(showArray, hideInv, hideDelay)) {
        log_user("[SHYLABELS] Could not schedule hide; nothing changed.\n");
        goto fail;
    }

    // State dictionary (detach-proof stop / restore).
    uint64_t owner = sl_state_owner();
    uint64_t dictCls = r_class("NSMutableDictionary");
    uint64_t state = r_is_objc_ptr(dictCls)
        ? r_msg2_main(dictCls, "dictionary", 0, 0, 0, 0) : 0;
    if (!owner || !r_is_objc_ptr(state)) goto fail;
    {
        uint64_t retained = r_msg2_main(state, "retain", 0, 0, 0, 0);
        if (r_is_objc_ptr(retained)) state = retained;
    }
    uint64_t viewsArray = sl_remote_array(views, viewCount);
    uint64_t alphasArray = sl_remote_array(NULL, 0);
    for (int i = 0; i < viewCount; i++) {
        uint64_t num = sl_number_double(origAlphas[i]);
        sl_array_add(alphasArray, num);
    }
    uint64_t hideStepsArray = sl_remote_array(hideStepInvs, fadeSteps);
    uint64_t observers = sl_remote_array(NULL, 0);
    sl_dict_set(state, "views", viewsArray);
    sl_dict_set(state, "origAlphas", alphasArray);
    sl_dict_set(state, "pan", pan);
    sl_dict_set(state, "showInv", showInv);
    sl_dict_set(state, "hideInv", hideInv);
    sl_dict_set(state, "hideStepInvs", hideStepsArray);
    sl_dict_set(state, "showProgram", showArray);
    sl_dict_set(state, "hideProgram", hideArray);
    for (int s = 0; s < fadeSteps; s++) {
        char key[32];
        snprintf(key, sizeof(key), "hideStepProgram%d", s);
        sl_dict_set(state, key, hideStepArrays[s]);
    }
    sl_dict_set(state, "observers", observers);

    // Repair timer + lock observers re-assert the hidden state (labels
    // must not stay up after lock/unlock or a SpringBoard relayout).
    uint64_t timer = 0;
    {
        uint64_t timerCls = r_class("NSTimer");
        if (r_is_objc_ptr(timerCls) &&
            r_responds(timerCls,
                       "scheduledTimerWithTimeInterval:invocation:repeats:")) {
            double interval = SL_REPAIR_INTERVAL;
            uint8_t repeats = 1;
            timer = r_msg2_main_raw(
                timerCls, "scheduledTimerWithTimeInterval:invocation:repeats:",
                &interval, sizeof(interval),
                &hideInv, sizeof(hideInv),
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
    sl_dict_set(state, "timer", timer);

    {
        uint64_t centerCls = r_class("NSNotificationCenter");
        uint64_t center = r_is_objc_ptr(centerCls)
            ? sl_msg0_main(centerCls, "defaultCenter") : 0;
        const char *names[] = {
            "SBLockScreenDimmedNotification",
            "SBLockScreenUndimmedNotification",
        };
        if (r_is_objc_ptr(center)) {
            for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
                uint64_t name = r_nsstr_retained(names[i]);
                if (!r_is_objc_ptr(name)) continue;
                r_msg2_main(center, "addObserver:selector:name:object:",
                            hideInv, r_sel("invoke"), name, 0);
                r_msg2(name, "release", 0, 0, 0, 0);
            }
            sl_array_add(observers, hideInv);
        }
    }

    sl_assoc_set(owner, "cyanideShyLabelsState", state);

    // Go live: extra target on the scroll view's own pan recognizer
    // (StageStrip precedent: NSInvocation target, action @selector(invoke);
    // the recognizer argument register is ignored by -invoke), then hide
    // immediately (final fade step) so labels start shy.
    r_msg2_main(pan, "addTarget:action:", showInv, r_sel("invoke"), 0, 0);
    r_msg2_main(hideStepInvs[fadeSteps - 1], "invoke", 0, 0, 0, 0);

    double verify = sl_read_double(views[0], "iconLabelAlpha", -1);
    printf("[SHYLABELS] applied views=%d origZero=%d hideDelay=%.2f "
           "fade=%.2f steps=%d timer=%d verifyAlpha0=%.3f\n",
           viewCount, origZero, hideDelay, fade, fadeSteps,
           r_is_objc_ptr(timer) ? 1 : 0, verify);
    log_user("[SHYLABELS] ShyLabels active (%d icons). Labels appear while "
             "paging.\n", viewCount);

    // Release our +1s; the state dictionary retains everything.
    r_msg2_main(state, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(viewsArray)) r_msg2_main(viewsArray, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(alphasArray)) r_msg2_main(alphasArray, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(hideStepsArray)) r_msg2_main(hideStepsArray, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(observers)) r_msg2_main(observers, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(showArray)) r_msg2_main(showArray, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(showInv)) r_msg2_main(showInv, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(hideArray)) r_msg2_main(hideArray, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(hideInv)) r_msg2_main(hideInv, "release", 0, 0, 0, 0);
    for (int s = 0; s < fadeSteps; s++) {
        if (r_is_objc_ptr(hideStepArrays[s])) {
            r_msg2_main(hideStepArrays[s], "release", 0, 0, 0, 0);
        }
        if (r_is_objc_ptr(hideStepInvs[s])) {
            r_msg2_main(hideStepInvs[s], "release", 0, 0, 0, 0);
        }
    }
    return true;

fail:
    // Nothing was installed yet (pan target/timer/observers are only
    // armed after the state dictionary is published); just drop our +1s.
    if (r_is_objc_ptr(showArray)) r_msg2_main(showArray, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(showInv)) r_msg2_main(showInv, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(hideArray)) r_msg2_main(hideArray, "release", 0, 0, 0, 0);
    if (r_is_objc_ptr(hideInv)) r_msg2_main(hideInv, "release", 0, 0, 0, 0);
    for (int s = 0; s < SL_FADE_STEPS; s++) {
        if (r_is_objc_ptr(hideStepArrays[s])) {
            r_msg2_main(hideStepArrays[s], "release", 0, 0, 0, 0);
        }
        if (r_is_objc_ptr(hideStepInvs[s])) {
            r_msg2_main(hideStepInvs[s], "release", 0, 0, 0, 0);
        }
    }
    return false;
}

bool shylabels_refresh_in_session(ShyLabelsConfig config)
{
    return shylabels_apply_in_session(config);
}
