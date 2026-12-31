//
//  test_recipes.m
//  Cyanide
//
//  See test_recipes.h.
//

#import "test_recipes.h"
#import "remote_objc.h"
#import "../LogTextView.h"

#import <stdio.h>
#import <string.h>

static uint64_t tr_assoc_get(uint64_t owner, const char *keyName)
{
    uint64_t key = r_sel(keyName);
    if (!r_is_objc_ptr(owner) || !key) return 0;
    uint64_t value = r_dlsym_call(R_TIMEOUT, "objc_getAssociatedObject",
                                  owner, key, 0, 0, 0, 0, 0, 0);
    return r_is_objc_ptr(value) ? value : 0;
}

static void tr_assoc_set(uint64_t owner, const char *keyName, uint64_t value)
{
    uint64_t key = r_sel(keyName);
    if (!r_is_objc_ptr(owner) || !key) return;
    r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject",
                 owner, key, value, 1 /* RETAIN_NONATOMIC */, 0, 0, 0, 0);
}

bool test_recipe_run_in_session(const char *className, bool increase)
{
    if (!className || !className[0]) return false;
    uint64_t cls = r_class(className);
    if (!r_is_objc_ptr(cls)) {
        log_user("[TESTRECIPE] %s class missing; nothing changed.\n",
                 className);
        return false;
    }
    uint64_t appCls = r_class("UIApplication");
    uint64_t app = r_is_objc_ptr(appCls)
        ? r_msg2_main(appCls, "sharedApplication", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(app)) return false;

    // Retain one instance per recipe class in SpringBoard so
    // increase/decrease pairs and toggle state survive the session.
    uint64_t dict = tr_assoc_get(app, "cyanideTestRecipeInstances");
    if (!r_is_objc_ptr(dict)) {
        uint64_t dictCls = r_class("NSMutableDictionary");
        dict = r_is_objc_ptr(dictCls)
            ? r_msg2_main(dictCls, "dictionary", 0, 0, 0, 0) : 0;
        if (!r_is_objc_ptr(dict)) return false;
        uint64_t retained = r_msg2_main(dict, "retain", 0, 0, 0, 0);
        if (r_is_objc_ptr(retained)) dict = retained;
        tr_assoc_set(app, "cyanideTestRecipeInstances", dict);
        r_msg2_main(dict, "release", 0, 0, 0, 0);
    }
    uint64_t key = r_nsstr_retained(className);
    if (!r_is_objc_ptr(key)) return false;
    uint64_t recipe = r_msg2_main(dict, "objectForKey:", key, 0, 0, 0);
    bool reused = r_is_objc_ptr(recipe);
    if (!reused) {
        recipe = r_msg2_main(cls, "alloc", 0, 0, 0, 0);
        recipe = r_is_objc_ptr(recipe)
            ? r_msg2_main(recipe, "init", 0, 0, 0, 0) : 0;
        if (r_is_objc_ptr(recipe))
            r_msg2_main(dict, "setObject:forKey:", recipe, key, 0, 0);
    }
    r_msg2(key, "release", 0, 0, 0, 0);
    if (!r_is_objc_ptr(recipe)) {
        log_user("[TESTRECIPE] %s init failed; nothing changed.\n",
                 className);
        return false;
    }
    char title[128] = {0};
    if (r_responds(recipe, "title")) {
        uint64_t titleObj = r_msg2_main(recipe, "title", 0, 0, 0, 0);
        if (r_is_objc_ptr(titleObj))
            r_read_nsstring(titleObj, title, sizeof(title));
    }
    const char *sel = increase ? "handleVolumeIncrease"
                               : "handleVolumeDecrease";
    if (!r_responds(recipe, sel)) {
        log_user("[TESTRECIPE] %s does not respond to %s; nothing changed.\n",
                 className, sel);
        return false;
    }
    printf("[TESTRECIPE] diag: class=%s title=%s direction=%s reused=%d\n",
           className, title[0] ? title : "?", increase ? "increase" : "decrease",
           reused ? 1 : 0);
    r_msg2_main(recipe, sel, 0, 0, 0, 0);
    // One-way honesty: there is no per-recipe reset/stop. Decrease
    // is the recipe's own volume-down step — for some recipes it
    // undoes an increase, for others (battery charge/count) it is
    // just the opposite step, and which is which is not verified
    // per recipe, so it is never labelled a reset here. Stateful
    // effects (forced status-bar hidden, recording overrides) last
    // until the recipe's own decrease undoes them or a respring
    // discards the retained instance and its state.
    log_user("[TESTRECIPE] %s (%s) %s sent. No reset exists for "
             "recipes: Decrease is the recipe's own step, not a "
             "verified undo; stateful effects last until then or a "
             "respring.\n", className,
             title[0] ? title : "?", increase ? "increase" : "decrease");
    return true;
}
