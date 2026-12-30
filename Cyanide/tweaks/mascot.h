#pragma once

#import <Foundation/Foundation.h>
#include <stdbool.h>

// Mascot: an original 3D character living in a small SpringBoard overlay
// window, visible over the home screen, lock screen and other apps.
// Rendering is SceneKit (dlopened in SpringBoard; not linked there).
// The default mascot is built from SceneKit primitives (no third-party
// model assets); the user can replace it with their own model file
// (.scn/.dae/.obj/.usdz via SCNScene sceneWithURL:; .glb/.gltf are
// converted app-side to .scn first). Movement is a
// CAKeyframeAnimation walk along the bottom edge plus a bob, so it keeps
// running in SpringBoard after Cyanide detaches. Tap makes it jump
// (gesture recognizer -> NSInvocation). Dragging is not possible without
// injected code; position is set from settings.

typedef struct {
    NSString *modelPath; // absolute path, or nil for the built-in mascot
    double size;         // window size in pt (default 96)
    double speed;        // walk/bob speed multiplier (default 1)
    double bottomInset;  // distance from screen bottom in pt (default 24)
    BOOL walk;           // walk back and forth along the bottom
    BOOL hideOnLock;     // hide while the lock screen is dimmed/locked
} MascotConfig;

bool mascot_apply_in_session(MascotConfig config);
bool mascot_stop_in_session(void);
void mascot_forget_remote_state(void);
