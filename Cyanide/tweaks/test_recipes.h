//
//  test_recipes.h
//  Cyanide
//
//  SpringBoard TestRecipe launcher. Facts from the 24A446 binaries
//  (sweep/audit-sb-surface.md): 47 SBTestRecipe classes, each with
//  -title and -handleVolumeIncrease/-handleVolumeDecrease. The
//  proper route (prototyped daemon picks the active recipe, volume
//  keys arrive through SBPrototypeController's isInternalInstall
//  gate) is dead in this environment, but the recipes themselves
//  have no internal gate, so they can be instantiated and called
//  directly in a SpringBoard session. Only the 25 classified safe
//  for direct launch are exposed; 15 conditional (scene/state/
//  restore parts missing) and 7 dangerous are excluded, not
//  silently degraded. Instances are retained in SpringBoard so
//  increase/decrease pairs keep their state.
//

#ifndef test_recipes_h
#define test_recipes_h

#import <stdbool.h>

// increase=true -> -handleVolumeIncrease, false -> -handleVolumeDecrease.
// One-way/stateful by design: no per-recipe reset or stop exists.
// Decrease is each recipe's own volume-down step, not a verified
// undo (for counter recipes it is the opposite step); stateful
// effects last until that step undoes them or a respring discards
// the retained instance. The run log states this every time.
bool test_recipe_run_in_session(const char *className, bool increase);

#endif /* test_recipes_h */
