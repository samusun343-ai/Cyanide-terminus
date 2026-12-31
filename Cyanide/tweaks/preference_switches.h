//
//  preference_switches.h
//  Cyanide
//
//  On/off settings iOS 27 already has but doesn't show: parallax, Liquid Glass
//  and the AirDrop time limit. Each is one value in a preference file, so no
//  SpringBoard session is needed.
//
//  Setting names from Facet by huamidev (GPL-3.0,
//  https://github.com/huami1314/Facet), which credits Nugget by leminlimez
//  (https://github.com/leminlimez/Nugget). No code was copied.
//

#import <Foundation/Foundation.h>

// Liquid Glass in Settings → Tweaks, split by risk so the safe switches can
// ship without the rest. These three were one macro; keep them separate.
//
// The Settings entry and the four specular/shadow rows: SBDisableDockSpecular,
// SBDisableFolderSpecular, SBDisableWidgetSpecular and
// SBExcludeAllClearGlassShadows. Highlights and shadows only.
#define CYANIDE_LIQUID_GLASS_AVAILABLE 1
// The "Dock Without Glass" (SBDisableGlassDock, which paints the dock grey)
// and "Lock Screen Without Glass" (SBDisallowGlassLockScreen, unverified)
// rows. Off until each has its own device verdict. Restore must still write
// both keys @NO so a value set by an older build can be undone.
#define CYANIDE_GLASS_DOCK_AVAILABLE 0
// darksword_tweaks hide-dock-background also force-zeroing
// SBDockView._applyGlass. That was tied to the Liquid Glass entry above, so
// re-enabling the specular/shadow rows would have silently changed that
// tweak too. It stays off while SBDisableGlassDock is not offered; only
// revisit it together with CYANIDE_GLASS_DOCK_AVAILABLE.
#define CYANIDE_DOCK_GLASS_FORCE_ZERO 0

typedef NS_ENUM(NSInteger, CYSwitchFile) {
    CYSwitchFileGlobal,    // SpringBoard's settings, through the global ones; needs a respring
    CYSwitchFileSharing,   // AirDrop; takes effect right away
};

extern NSString * const kCYSwitchNoParallax;
extern NSString * const kCYSwitchNoAirDropLimit;
extern NSString * const kCYSwitchNoDockHighlight;
extern NSString * const kCYSwitchNoFolderHighlight;
extern NSString * const kCYSwitchNoWidgetHighlight;
extern NSString * const kCYSwitchNoGlassShadows;
extern NSString * const kCYSwitchNoGlassDock;
extern NSString * const kCYSwitchNoGlassLockScreen;

// All blocking: off the main thread. None of them starts a kernel run.
// nil if the file can't be read.
NSDictionary<NSString *, NSNumber *> *cy_switches_read(CYSwitchFile file, NSArray<NSString *> *keys);
// @YES turns a setting on. @NO puts back what was there before, or removes it.
// Other settings in the file stay. YES once the file has all of them.
BOOL cy_switches_set(CYSwitchFile file, NSDictionary<NSString *, NSNumber *> *changes);
