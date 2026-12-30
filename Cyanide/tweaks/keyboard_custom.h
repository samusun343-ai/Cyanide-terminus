//
//  keyboard_custom.h
//  Cyanide
//
//  Keyboard customization (24A446 TextInput / KeyboardSettings /
//  UIKitCore). Classic keyboard tweaks (Laetus/NudeKeys themes,
//  Barmoji emoji bar, Keyboard Accio globe-key switching,
//  SwipeSelection cursor swipes) all hook the keyboard UI itself.
//  On 27.0.1 that UI is a remote keyboard hosted outside both the
//  app and SpringBoard (_UIRemoteKeyboards / UIRemoteKeyboardWindow
//  in UIKitCore, KeyboardArbiter, the hidden InputUI app), so no
//  Cyanide session can reach it and none of that code is copied
//  here (Laetus/NudeKeys are closed, Bloard is modified-zlib with a
//  commercial exclusion, Keyboard Accio is MIT but hook-based).
//  Theming, extra keys and keyboard gestures on the stock keyboard
//  are therefore not possible from here; they are provided instead
//  by the bundled Cyanide Keyboard extension (CyanideKeyboard/),
//  which is our own keyboard and needs no injection.
//
//  What is reachable is the backing store TIPreferencesController
//  reads. _configureDomains/_configurePreferences in 24A446 TextInput
//  configure 165 unique key+domain pairs across 8 domains, each
//  domain with its own Darwin change notification. This file writes
//  the bool keys whose meaning and registered default are confirmed
//  from that disassembly, flushes cfprefsd, posts the domain's real
//  notification, and reads back. A missing key means the registered
//  default, not NO. Numeric/array/computed-default keys (pro layout,
//  language indicator, live conversion, ...) are not guessed at,
//  and AppleKeyboards itself is only reported, never rewritten:
//  an invalid input-mode ID could leave no keyboard at all.
//

#ifndef keyboard_custom_h
#define keyboard_custom_h

#import <Foundation/Foundation.h>

typedef struct {
    const char *title;
    const char *domain;       // preference domain (file is <domain>.plist)
    const char *key;          // real key string from 24A446 TextInput
    BOOL defaultOn;           // TIPreferencesController registered default
    const char *note;
} KBKey;

// NULL-title terminated.
const KBKey *kb_keys(void);

// Effective current values, keyed "domain/key" (missing = default).
// nil if any domain file cannot be read. Blocking; off main thread.
NSDictionary<NSString *, NSNumber *> *kb_read(void);

// Toggle one key by "domain/key" id, saving the original first.
// Turning back to the original state restores it (or removes the
// key). Readback verified, domain notification posted.
// Logs [KEYBOARD] lines. Blocking; off the main thread.
BOOL kb_set(NSString *domainKey, BOOL on);

// Restore every key Cyanide changed to its original value.
BOOL kb_restore_all(void);

// Read-only probe: log every effective value plus the enabled
// AppleKeyboards list from .GlobalPreferences. Changes nothing.
void kb_probe(void);

#endif /* keyboard_custom_h */
