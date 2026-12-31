//
//  camera_hidden.h
//  Cyanide
//
//  Camera hidden settings (24A446 CameraUI, 11,550,720 bytes).
//  The Camera app has a real internal settings menu:
//  CAMPreviewViewController creates an internal-settings swipe
//  gesture (setupStatusBarInternalSettingsGestureOnInternalDevices,
//  _showInternalSettings:, CAMChromeConfigurator showInternalSettings)
//  gated by CAMCaptureCapabilities.isInternalInstall (MobileGestalt
//  apple-internal-install). The Camera process cannot be given a
//  session on iOS 27, so that menu itself cannot be enabled here;
//  the missing piece is an internal-install answer or Camera
//  process reachability, and this file does not claim either.
//
//  What can be written is the backing store the menu edits:
//  CAMUserPreference* keys (198 in the binary) and
//  CAMFeatureDevelopment* keys (135) in the com.apple.camera
//  preference domain (CameraSettings.plist defaults=com.apple.camera
//  in 24A446). Writing a key is not the internal menu, and a key
//  whose capability ivar (307 bools in CAMCaptureCapabilities:
//  proResVideo, back4k120, spatial, cinematic, histogram,
//  intelligenceMode, ...) is false on this device will simply not
//  surface. That limit is stated in the UI and the log; readback
//  proves the file write, not that Camera honoured it.
//

#ifndef camera_hidden_h
#define camera_hidden_h

#import <Foundation/Foundation.h>

typedef struct {
    const char *title;
    const char *key;    // real key string from 24A446 CameraUI
    const char *note;   // what it gates; capability caveat where relevant
} CAMHiddenKey;

// NULL-title terminated.
const CAMHiddenKey *cam_hidden_keys(void);

// Current values from com.apple.camera.plist (missing = @NO).
// nil if the file cannot be read. Blocking; off the main thread.
NSDictionary<NSString *, NSNumber *> *cam_hidden_read(void);

// Toggle one key, saving the original value first. Turning off
// restores the original (or removes the key). Readback verified.
// Histogram, Front+Rear video and Intelligence mode each have a
// user-preference/feature-development twin pair: toggling either
// row writes both keys together, each with its own saved original.
// Logs [CAMHIDDEN] lines. Blocking; off the main thread.
BOOL cam_hidden_set(NSString *key, BOOL on);

// Restore every key Cyanide changed to its original value.
BOOL cam_hidden_restore_all(void);

#endif /* camera_hidden_h */
