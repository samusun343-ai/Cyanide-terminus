//
//  stage_manager.h
//  Cyanide
//
//  Stage Manager (Flexible windowing) on iPhone without the
//  MobileGestalt device-class rewrite that turns every process into
//  Pad idiom and breaks app aspect/layout. Facts from the 24A446
//  binaries (sweep/audit-stage-manager.md): capability is decided by
//  SBPlatformController._medusaCapabilities (crushed to 0 unless
//  EffectiveDeviceClass==2), the Flexible/Chamois feature storage
//  bytes, and SBAppSwitcherDefaults. This tweak writes only those
//  SpringBoard-internal values, saves originals, and restores them
//  on disable. Device class / idiom are never touched.
//

#ifndef stage_manager_h
#define stage_manager_h

#import <stdbool.h>

bool stage_manager_enable_in_session(void);
bool stage_manager_disable_in_session(void);
bool stage_manager_official_page_in_session(void);

#endif /* stage_manager_h */
