//
//  keyboard_custom.m
//  Cyanide
//
//  See keyboard_custom.h. Same careful preference-file path as
//  camera_hidden.m, extended to several domains: flush cfprefsd
//  caches, save originals in Cyanide's own defaults before the
//  first change, write through cy_preference_file_change, read
//  back after a settle, then post the domain's real Darwin
//  notification (from TIPreferencesController._configureDomains
//  in 24A446 TextInput) so keyboard processes reload.
//

#import "keyboard_custom.h"
#import "update_blocker.h"
#import "../kexploit/terminus_sbx.h"
#import "../utils/file_access.h"
#include <dlfcn.h>
#include <notify.h>
#include <string.h>
#include <unistd.h>

extern void log_user(const char *fmt, ...);

static NSString * const kKBFolder = @"/private/var/mobile/Library/Preferences";
static NSString * const kKBOriginals = @"KeyboardCustomOriginals";

#define PREFS "com.apple.keyboard.preferences"
#define INTERNAL "com.apple.keyboard"
#define CP "com.apple.keyboard.ContinuousPath"
#define SOUNDS "com.apple.preferences.sounds"
#define INPUTMODE "com.apple.InputModePreferences"

// Every key/domain/default below is from _configurePreferences in
// 24A446 TextInput (165 unique pairs; bool keys with a confirmed
// meaning only). Internal-domain keys may still be gated by
// internal install in the keyboard process; the note says so and
// readback only proves the file write.
static const KBKey kKeys[] = {
    { "Predictive Assistant Bar", PREFS, "KeyboardAssistant", YES,
      "Assistant/predictive bar above the keyboard." },
    { "Auto-Correction", PREFS, "KeyboardAutocorrection", YES,
      "Correct misspelled words while typing." },
    { "Auto-Capitalization", PREFS, "KeyboardAutocapitalization", YES,
      "Capitalize sentence starts." },
    { "Check Spelling", PREFS, "KeyboardCheckSpelling", YES,
      "Underline misspellings." },
    { "Inline Completion", PREFS, "KeyboardInlineCompletion", YES,
      "Inline predictive completions in the text field." },
    { "Math Expression Completion", PREFS, "KeyboardMathExpressionCompletion", YES,
      "Offer math results as keyboard suggestions." },
    { "Smart Quotes", PREFS, "SmartQuotesEnabled", YES,
      "Curly quotes instead of straight quotes." },
    { "Smart Dashes", PREFS, "SmartDashesEnabled", YES,
      "Double hyphen becomes an em dash." },
    { "Period Shortcut", PREFS, "KeyboardPeriodShortcut", YES,
      "Double-tap space for period + space." },
    { "Caps Lock", PREFS, "KeyboardCapsLock", YES,
      "Double-tap shift for caps lock." },
    { "Smart Insert/Delete", PREFS, "SmartInsertDeleteEnabled", YES,
      "Adjust surrounding spaces when inserting/deleting words." },
    { "Prediction Bar", PREFS, "KeyboardShowPredictionBar", YES,
      "Show the prediction candidate bar." },
    { "Predictive Text", PREFS, "KeyboardPrediction", YES,
      "Predictive candidates themselves." },
    { "Trackpad Cursor (Allow Paddle)", PREFS, "KeyboardAllowPaddle", YES,
      "Long-press spacebar trackpad cursor. The stock equivalent of SwipeSelection-style cursor movement." },
    { "Show Memoji", PREFS, "ShowMemoji", YES,
      "Memoji in the emoji keyboard." },
    { "Show Stickers", PREFS, "ShowStickers", YES,
      "Stickers in the emoji keyboard." },
    { "Emoji Keyboard Allowed", PREFS, "EmojiKeyboardAllowed", YES,
      "Allow the emoji keyboard at all." },
    { "Automatic Minimization", PREFS, "AutomaticMinimizationEnabled", YES,
      "Keyboard auto-minimizes in some contexts." },
    { "Suppress Automatic Minimization", PREFS, "SuppressAutomaticMinimization", NO,
      "Suppress that auto-minimization." },
    { "Split Keyboard (Default Context)", PREFS, "KeyboardShouldSplitInDefaultContext", NO,
      "Split layout in the default context. iPad idiom feature; may not surface on iPhone." },
    { "Split Keyboard (Split-Preferring)", PREFS, "KeyboardShouldSplitInSplitPreferringContext", YES,
      "Split layout where the context prefers it. iPad idiom feature." },
    { "Floating Keyboard State", PREFS, "KeyboardIsFloating", NO,
      "Persisted floating state. iPad idiom feature; may not surface on iPhone." },
    { "Riven Keyboard", PREFS, "RivenKeyboard", YES,
      "Meaning not confirmed from the binary; registered default is on." },
    { "Floating Keyboard Enabled", INTERNAL, "KeyboardFloatingEnabled", YES,
      "Internal domain. Allow floating keyboard; may be internal-gated." },
    { "Globe Key Experiments", INTERNAL, "KeyboardGlobeKeyExperiments", NO,
      "Internal domain experiment flag for the globe key." },
    { "Multilingual Keyboard", INTERNAL, "KeyboardMultilingualEnabled", YES,
      "Multilingual typing in one keyboard." },
    { "Swipe Progressive Candidates", INTERNAL, "KeyboardContinuousPathProgressiveCandidatesEnabled", YES,
      "Progressive candidates while swipe-typing." },
    { "Swipe Completes Words", INTERNAL, "KeyboardContinuousPathCompletesWords", YES,
      "Swipe-typing completes the current word." },
    { "Swipe Pause Detection", INTERNAL, "KeyboardContinuousPathDetectPause", NO,
      "Detect pauses during swipe-typing." },
    { "Space After Predictive Input", INTERNAL, "KeyboardInsertsSpaceAfterPredictiveInput", NO,
      "Insert a space after accepting a prediction." },
    { "Swipe Retrocorrection", INTERNAL, "KeyboardContinuousPathRetrocorrection", YES,
      "Retroactively correct earlier swipe-typed words." },
    { "CJK Swipe Typing", INTERNAL, "KeyboardCJContinuousPathEnabled", YES,
      "Continuous-path typing for Chinese/Japanese keyboards." },
    { "Swipe Colorful Effect", INTERNAL, "KeyboardCPUIColorfulEffect", NO,
      "Internal domain. Colorful swipe-path effect." },
    { "Swipe Spotlight Effect", INTERNAL, "KeyboardCPUISpotlightEffect", NO,
      "Internal domain. Spotlight swipe-path effect." },
    { "Swipe Modal Punctuation Plane", INTERNAL, "KeyboardCPUIModalPunctuationPlane", NO,
      "Internal domain. Modal punctuation plane while swipe-typing." },
    { "Dictation Key Always Enabled", INTERNAL, "DictationKeyAlwaysEnabled", NO,
      "Internal domain. Always show the dictation key." },
    { "Typo Tracker Button", INTERNAL, "TypoTrackerButton", YES,
      "Internal domain. Typo-tracker button." },
    { "Handwriting Capture", INTERNAL, "HandwritingCaptureEnabled", NO,
      "Internal domain. Handwriting capture." },
    { "Swipe To Tab", INTERNAL, "KeyboardSwipeToTab", NO,
      "Internal domain. Swipe gesture to tab." },
    { "Show Extra Layouts", INTERNAL, "ShowExtraLayouts", NO,
      "Internal domain. Extra keyboard layouts in the picker." },
    { "Inline Completions Open-Ended", INTERNAL, "KeyboardInlineCompletionsOpenEnded", YES,
      "Open-ended inline completions." },
    { "Skip Candidate Quality Filter", INTERNAL, "KeyboardSkipCandidateQualityFilter", NO,
      "Internal domain. Skip the candidate quality filter." },
    { "Relaxed OVS Policy", INTERNAL, "KeyboardAllowRelaxedOVSPolicy", NO,
      "Internal domain. Relaxed on-vocabulary policy." },
    { "Swipe Typing (Continuous Path)", CP, "KeyboardContinuousPathEnabled", YES,
      "Slide-to-type itself." },
    { "Swipe Delete Whole Word", CP, "KeyboardContinuousPathDeleteWholeWord", YES,
      "Delete removes the whole swipe-typed word." },
    { "Keyboard Click Sound", SOUNDS, "keyboard-audio", YES,
      "Key click audio." },
    { "Space Confirmation (CJK)", INPUTMODE, "SpaceConfirmation", YES,
      "Space confirms the candidate (CJK input modes)." },
    { "Software Live Conversion (Japanese)", INPUTMODE, "SoftwareLiveConversion", NO,
      "Software live conversion for Japanese input." },
    { "Conversion On Search Field (Japanese)", INPUTMODE, "ConversionOnSearchField", YES,
      "Kana-kanji conversion in search fields." },
    { "Smart Fullwidth Space", INPUTMODE, "SmartFullwidthSpace", YES,
      "Smart fullwidth space handling (CJK input modes)." },
    { NULL, NULL, NULL, NO, NULL },
};

const KBKey *kb_keys(void) { return kKeys; }

// Domain -> Darwin notification, from _configureDomains (24A446).
static const char *kb_notification(const char *domain)
{
    if (!strcmp(domain, PREFS)) return "AppleKeyboardsSettingsChangedNotification";
    if (!strcmp(domain, INTERNAL)) return "AppleKeyboardsInternalSettingsChangedNotification";
    if (!strcmp(domain, CP)) return "AppleKeyboardsContinuousPathSettingsChangedNotification";
    if (!strcmp(domain, SOUNDS)) return "com.apple.preferences.sounds.keyboard-audio.changed";
    if (!strcmp(domain, INPUTMODE)) return "AppleKeyboardsInputModeChangedNotification";
    return NULL;
}

static const KBKey *kb_find(NSString *domainKey)
{
    for (const KBKey *k = kKeys; k->title; k++) {
        NSString *keyId = [NSString stringWithFormat:@"%s/%s", k->domain, k->key];
        if ([keyId isEqualToString:domainKey]) return k;
    }
    return NULL;
}

static NSString *kb_path(const char *domain)
{
    return [kKBFolder stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%s.plist", domain]];
}

static BOOL kb_accessible(void)
{
    return access(kKBFolder.fileSystemRepresentation, R_OK | W_OK | X_OK) == 0;
}

static void kb_get_access(void)
{
    if (kb_accessible()) return;
    (void)file_access_ensure(nil);
    (void)file_access_ensure_path(kKBFolder);
    if (!kb_accessible()) (void)terminus_sbx_escape(nil);
}

static NSDictionary *kb_load(const char *domain)
{
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfFile:kb_path(domain) options:0 error:&error];
    if (!data) {
        BOOL missing = [error.domain isEqualToString:NSCocoaErrorDomain] &&
                       error.code == NSFileReadNoSuchFileError;
        return missing && kb_accessible() ? @{} : nil;
    }
    id plist = [NSPropertyListSerialization propertyListWithData:data options:0
                                                          format:nil error:nil];
    return [plist isKindOfClass:NSDictionary.class] ? plist : nil;
}

static BOOL kb_effective(const KBKey *k, NSDictionary *plist)
{
    id value = plist[@(k->key)];
    if (!value) return k->defaultOn;
    return [value respondsToSelector:@selector(boolValue)] && [value boolValue];
}

static void kb_flush(const char *domain)
{
    void (*flush)(CFStringRef, CFStringRef) =
        dlsym(RTLD_DEFAULT, "_CFPreferencesFlushCachesForIdentifier");
    if (flush) {
        CFStringRef domainId = CFStringCreateWithCString(NULL, domain, kCFStringEncodingUTF8);
        if (domainId) { flush(domainId, kCFPreferencesCurrentUser); CFRelease(domainId); }
    }
}

NSDictionary<NSString *, NSNumber *> *kb_read(void)
{
    kb_get_access();
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    NSMutableDictionary *cache = [NSMutableDictionary dictionary];
    for (const KBKey *k = kKeys; k->title; k++) {
        NSString *domain = @(k->domain);
        if (!cache[domain]) {
            NSDictionary *plist = kb_load(k->domain);
            if (!plist) {
                log_user("[KEYBOARD] %s.plist can't be read.\n", k->domain);
                return nil;
            }
            cache[domain] = plist;
        }
        NSString *keyId = [NSString stringWithFormat:@"%s/%s", k->domain, k->key];
        result[keyId] = @(kb_effective(k, cache[domain]));
    }
    return result;
}

static BOOL kb_write(const KBKey *k, id edit)
{
    kb_flush(k->domain);
    if (!cy_preference_file_change(kb_path(k->domain), @{ @(k->key): edit }))
        return NO;
    kb_flush(k->domain);
    usleep(1000000);   // still there once cfprefsd had time to write?
    const char *note = kb_notification(k->domain);
    if (note) notify_post(note);
    return YES;
}

BOOL kb_set(NSString *domainKey, BOOL on)
{
    const KBKey *k = kb_find(domainKey);
    if (!k) {
        log_user("[KEYBOARD] unknown key %s, nothing changed.\n", domainKey.UTF8String);
        return NO;
    }
    kb_get_access();
    NSDictionary *plist = kb_load(k->domain);
    if (!plist) {
        log_user("[KEYBOARD] %s: file can't be read, nothing changed.\n", k->key);
        return NO;
    }
    if (kb_effective(k, plist) == on) {
        log_user("[KEYBOARD] %s already %s (readback, default %s).\n",
                 k->key, on ? "on" : "off", k->defaultOn ? "on" : "off");
        return YES;
    }
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *originals =
        [[d dictionaryForKey:kKBOriginals] ?: @{} mutableCopy];
    id edit;
    if (on != k->defaultOn) {
        // First change away from stock: remember the exact original.
        if (!originals[domainKey])
            originals[domainKey] = plist[@(k->key)] ?: NSNull.null;
        edit = @(on);
    } else {
        edit = originals[domainKey] ?: NSNull.null;
    }
    // Saved before the change: a crash in between must not lose them.
    [d setObject:originals forKey:kKBOriginals];
    [d synchronize];
    BOOL ok = kb_write(k, edit);
    NSDictionary *now = ok ? kb_load(k->domain) : nil;
    ok = ok && now && kb_effective(k, now) == on;
    if (ok && on == k->defaultOn) {
        [originals removeObjectForKey:domainKey];
        [d setObject:originals.count ? originals : nil forKey:kKBOriginals];
        [d synchronize];
    }
    log_user("[KEYBOARD] verdict %s/%s -> %s: %s. Readback proves the file "
             "write and the %s notification was posted; whether the keyboard "
             "honours it (internal-domain keys may be gated) needs the "
             "on-device check.\n",
             k->domain, k->key, on ? "on" : "off", ok ? "saved" : "not saved",
             kb_notification(k->domain) ?: "none");
    return ok;
}

BOOL kb_restore_all(void)
{
    kb_get_access();
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSDictionary *originals = [d dictionaryForKey:kKBOriginals] ?: @{};
    int restored = 0, failed = 0;
    for (const KBKey *k = kKeys; k->title; k++) {
        NSString *keyId = [NSString stringWithFormat:@"%s/%s", k->domain, k->key];
        NSDictionary *plist = kb_load(k->domain);
        if (!plist) { failed++; continue; }
        BOOL stock = kb_effective(k, plist) == k->defaultOn && !plist[@(k->key)];
        if (stock && !originals[keyId]) continue;
        id edit = originals[keyId] ?: NSNull.null;
        if (kb_write(k, edit)) {
            NSDictionary *now = kb_load(k->domain);
            BOOL want = [edit isKindOfClass:NSNumber.class]
                        ? [edit boolValue] : k->defaultOn;
            if (now && kb_effective(k, now) == want) restored++;
            else failed++;
        } else {
            failed++;
        }
    }
    if (!failed) {
        [d setObject:nil forKey:kKBOriginals];
        [d synchronize];
    }
    log_user("[KEYBOARD] verdict restore: %d restored, %d failed.\n",
             restored, failed);
    return failed == 0;
}

void kb_probe(void)
{
    NSDictionary *values = kb_read();
    if (!values) {
        log_user("[KEYBOARD] verdict probe: preference files unreadable.\n");
        return;
    }
    int on = 0, total = 0;
    for (const KBKey *k = kKeys; k->title; k++) {
        NSString *keyId = [NSString stringWithFormat:@"%s/%s", k->domain, k->key];
        BOOL value = [values[keyId] boolValue];
        total++; on += value ? 1 : 0;
        log_user("[KEYBOARD] %s = %s (default %s)\n", keyId.UTF8String,
                 value ? "on" : "off", k->defaultOn ? "on" : "off");
    }
    // Enabled keyboards are reported only: rewriting AppleKeyboards
    // without input-mode validation could leave no keyboard.
    NSDictionary *global = kb_load(".GlobalPreferences");
    id keyboards = global[@"AppleKeyboards"];
    if ([keyboards isKindOfClass:NSArray.class]) {
        log_user("[KEYBOARD] AppleKeyboards (%lu): %s\n",
                 (unsigned long)[keyboards count],
                 [[keyboards componentsJoinedByString:@", "] UTF8String]);
    } else {
        log_user("[KEYBOARD] AppleKeyboards: not readable as an array.\n");
    }
    log_user("[KEYBOARD] verdict probe: %d/%d keys on. Theme/extra keys/"
             "gestures need the remote keyboard host process, which no "
             "Cyanide session reaches; they are not substituted here.\n",
             on, total);
}
