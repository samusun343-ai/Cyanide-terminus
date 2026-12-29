//
//  gravitylite.h
//  RemoteCall-only core port of Julio Verne's Gravity tweak.
//

#ifndef gravitylite_h
#define gravitylite_h

#import <stdbool.h>

typedef struct {
    bool includeDock;
    bool allowsRotation;
    bool includeWidgets;
    bool shakeEnabled;
    double magnitude;
    double bounce;
    double friction;
    double resistance;
    double angularResistance;
    double explosionForce;
    // 1.0 = default sensitivity; higher = easier to trigger.
    double shakeSensitivity;
} GravityLiteConfig;

// Result of gravitylite_healthcheck_in_session (transition watchdog).
enum {
    GL_HEALTH_OK = 0,              // state matches the current Home Screen
    GL_HEALTH_REAPPLIED = 1,       // transition detected; stopped+reapplied
    GL_HEALTH_STOPPED_EDITING = 2, // editing/jiggle: restored, reapply pending
    GL_HEALTH_UNSAFE = 3,          // could not (re)establish a safe state
    GL_HEALTH_NO_STATE = 4,        // nothing applied, nothing pending
};

bool gravitylite_apply_in_session(GravityLiteConfig config);
bool gravitylite_stop_in_session(void);
bool gravitylite_explosion_in_session(double force);
// Directed impulse (shake): angle in UIGravityBehavior convention
// (pi/2 = toward the bottom of the screen).
bool gravitylite_pulse_in_session(double force, double angle);
bool gravitylite_update_gravity_angle_in_session(double angle, double magnitude);
// In-place slider update of the running behaviors (no re-capture).
// Returns false when composition changed (Dock on/off) or no state,
// so the caller falls back to a full re-apply.
bool gravitylite_update_config_in_session(GravityLiteConfig config);
// Low-rate transition watchdog driven from the existing motion feed:
// page swipe, folder open/close, rotation/resize, editing/jiggle,
// purged/occluded list, Dock composition, behavior loss. Dangerous
// transitions restore first, then re-apply against the new layout;
// editing restores and defers re-apply until editing ends.
int gravitylite_healthcheck_in_session(GravityLiteConfig config);
void gravitylite_forget_remote_state(void);

#endif /* gravitylite_h */
