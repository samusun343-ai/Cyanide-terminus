//
//  lockglyph.h
//  Cyanide
//
//  LockGlyph: Apple Pay-style lock glyph animation on the lock screen,
//  reimplemented for Cyanide's RemoteCall model (no code of ours runs in
//  SpringBoard). Inspired by the classic LockGlyph / LockGlyphX tweaks
//  (epetousis/LockGlyphX); no upstream code is copied.
//
//  The glyph media is replaceable per state (idle / scanning / success /
//  failure): still image, animated image (GIF/APNG frame sequence), or video
//  (mp4/mov, incl. HEVC-with-alpha where the player renders it). A state with
//  no media falls back to the idle media, then to the built-in glyph.
//

#ifndef lockglyph_h
#define lockglyph_h

#import <stdbool.h>
#import <Foundation/Foundation.h>

typedef struct {
    // Absolute paths readable from SpringBoard, or nil for the built-in glyph.
    NSString *idleMediaPath;
    NSString *scanningMediaPath;
    NSString *successMediaPath;
    NSString *failureMediaPath;
    NSString *soundPath;        // played on success, nil = silent
    double size;                // glyph size in points (0 = default 64)
    double offsetY;             // vertical offset from glyph center
    double alpha;               // 0..1 (0 = default 1)
    double speed;               // animation speed multiplier (0 = default 1)
    bool loop;                  // loop animated/video media
    bool hideOriginal;          // hide the stock lock glyph underneath
    double tintRed, tintGreen, tintBlue; // built-in glyph tint, 0..1; all 0 = white
} LockGlyphConfig;

bool lockglyph_apply_in_session(LockGlyphConfig config);
bool lockglyph_stop_in_session(void);
void lockglyph_forget_remote_state(void);

#endif /* lockglyph_h */
