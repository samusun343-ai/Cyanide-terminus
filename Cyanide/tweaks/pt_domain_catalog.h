//
//  pt_domain_catalog.h
//  Cyanide
//
//  Single source for the PTDomain surface (Phase A, read-only):
//  the 68 PTDomain subclasses found in the iOS 27.0.1 (24A446)
//  binaries, grouped for the domain picker, plus the 29 curated
//  properties the read-back probe may read. Both the Settings
//  picker and the SpringBoard-side domain registration read this
//  table; do not hand-maintain a second copy of either list.
//
//  Curated set (29, all confirmed in the 24A446 dump, none
//  readonly): every Phase B bool from the curation plan (21),
//  useCustomSizingForNewWindows (Phase B-eligible), and the seven
//  legible Phase C doubles (Reachability yOffsetFactor, IdleTimer
//  durationInterval, Spotlight minTranslationToShowSpotlight, PiP
//  defaultContentSizeResetTimeout / inFlightHitTestPadding,
//  AppSwitcher grid/deckSwitcherPageScale). Deliberately excluded:
//  keep-alive/warn/cap timing doubles, center-window sizing
//  doubles (stage_manager owns neighbouring geometry), home-gesture
//  doubles (mistuning wedges navigation), enum/derived properties
//  (switcherStyle, simplicityOptions, freePositioning,
//  idleTimerDuration), navigation kill switches
//  (homeGestureEnabled, disableSystemGestures) and *Outlet actions.
//
//  Phase A is read-only: nothing in this catalog is written to a
//  settings object. No stock defaults are known for any curated
//  property, so none are recorded here; a later write phase must
//  capture the live value as the original before writing.
//

#ifndef pt_domain_catalog_h
#define pt_domain_catalog_h

#import <stdbool.h>
#import <stddef.h>

typedef enum {
    PTDomainGroupSpringBoard = 0,
    PTDomainGroupOtherFrameworks,
    PTDomainGroupUIKitInSpringBoard,
    PTDomainGroupCount,
} PTDomainGroup;

typedef struct {
    const char *className;    // PTDomain subclass, e.g. "SBAppSwitcherDomain"
    const char *friendlyName; // curated domains only; NULL otherwise
    PTDomainGroup group;
    bool curated;             // has curated properties below
} PTDomainInfo;

typedef struct {
    const char *domainClassName; // "" = SpringBoard root (SBRootSettings)
    const char *child;           // child settings getter, or NULL for root
    const char *property;        // confirmed property / getter name
    char type;                   // 'B' (BOOL) or 'd' (double)
    const char *title;           // friendly row title
    const char *note;            // caveat, or NULL
} PTCuratedProperty;

size_t pt_domain_catalog_count(void);
const PTDomainInfo *pt_domain_catalog_at(size_t index);
const PTDomainInfo *pt_domain_catalog_find(const char *className);
const char *pt_domain_group_title(PTDomainGroup group);
// Friendly name for a domain class, or the class name itself when the
// domain is not curated. "" (root) maps to "SpringBoard root settings".
const char *pt_domain_display_name(const char *className);

size_t pt_curated_property_count(void);
const PTCuratedProperty *pt_curated_property_at(size_t index);

#endif /* pt_domain_catalog_h */
