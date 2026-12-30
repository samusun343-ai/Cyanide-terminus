// Cyanide Keyboard — custom keyboard extension.
//
// The stock iOS 27 keyboard UI lives in a remote host process
// (InputUI / KeyboardArbiter) that no Cyanide session reaches, so
// classic injected tweaks (Laetus/NudeKeys themes, Barmoji emoji bar,
// extra keys, SwipeSelection gestures) cannot be applied to it.
// This extension is the supported route to the same three things:
// it is our own keyboard, so themes, extra keys and gestures are
// implemented here directly. Original implementation; the classic
// tweaks are credited for the ideas only, no code is copied
// (Laetus/NudeKeys closed source, Bloard modified zlib with a
// commercial exclusion, Barmoji/SwipeSelection license unconfirmed).
//
// Enable in Settings > General > Keyboard > Keyboards > Add New
// Keyboard > Cyanide Keyboard. Full Access is only used for the
// paste key; everything else works without it.

#import <UIKit/UIKit.h>

@interface KeyboardViewController : UIInputViewController
@end
