//
//  trash_ghost.h
//  Cyanide
//
//  Files Trash ghost entries: the file no longer exists, only
//  metadata remains (FPFS reconciliation row, Spotlight index, BRC
//  trash scope, or a provider-less domain cache), so the entry
//  shows in Trash but can neither be deleted nor restored. Facts
//  and repair ladder in sweep/audit-trash-files.md (24A446).
//  Repair is staged and non-destructive: scan (read-only) ->
//  backup (verified) -> daemon's own reconciliation (FPCK /
//  forceIngestion / Spotlight reindex) on user-chosen targets only.
//  Empty-trash, DB deletion and all-clear resets are never used.
//  This first step is the read-only entitlement probe that decides
//  whether the FileProvider client API answers under SpringBoard's
//  audit token.
//

#ifndef trash_ghost_h
#define trash_ghost_h

#import <stdbool.h>

// Read-only scan inside a SpringBoard session: dlopen FileProvider,
// list provider domains, check the daemon-connection repair entry
// points on the shared instance (they are instance methods; checking
// the class object always answers NO), and enumerate the provider
// trash union vs the search trash union so search-only (Spotlight
// index) ghost candidates are separated. Changes nothing.
bool trash_ghost_probe_in_session(void);

#endif /* trash_ghost_h */
