//
//  control_center.h
//  Cyanide
//
//  Control Center surface (sweep round 2). The Control Center UI
//  lives inside SpringBoard (SBControlCenterController, one per
//  window scene in 24A446; there is no sharedInstance), so
//  presenting/dismissing it and reading its state is direct SB
//  work. Adding modules is a different matter: no module registry
//  class exists in the extracted ControlCenterUIKit (67 classes,
//  content-module views only) or SpringBoard strings
//  (CCSModulePresentationEndpoint is the presentation side); the
//  data side is chronod (com.apple.chrono.controlcenter), whose
//  reachability the XPC probe decides. Module addition is
//  therefore not claimed here -- this is present/dismiss/diag
//  only, and the registry gap is stated, not substituted.
//  Notification Center internal settings already ride the SB
//  Internal domain picker (NCUNUIKitPrototypeDomain, 23 items).
//

#ifndef control_center_h
#define control_center_h

#import <stdbool.h>

// present: YES presents Control Center, NO dismisses it.
// Either way logs [CC] diag state before/after (controller,
// isVisible, isPresented, window, view controller class).
bool control_center_set_presented_in_session(bool present);

#endif /* control_center_h */
