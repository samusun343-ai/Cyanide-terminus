//
//  sb_internal_settings.h
//  Cyanide
//
//  Shows SpringBoard's own internal/prototype settings UI, from the real
//  iOS 27.0.1 (24A446) SpringBoard binary: SBPrototypeController and
//  SBRootSettings still exist there, and PrototypeToolsUI (linked into
//  SpringBoard) provides PTUISettingsController initWithRootSettings:.
//  This is not the MobileGestalt internal-features flag path.
//

#ifndef sb_internal_settings_h
#define sb_internal_settings_h

#import <stdbool.h>

// Present the internal settings UI in a SpringBoard overlay window.
// domainClassName: optional PTDomain subclass name (e.g. "SBAppSwitcherDomain")
// whose +rootSettings is shown instead of SBPrototypeController's rootSettings;
// NULL shows the SpringBoard root settings.
bool sb_internal_settings_show_in_session(const char *domainClassName);
bool sb_internal_settings_hide_in_session(void);
void sb_internal_settings_forget_remote_state(void);

#endif /* sb_internal_settings_h */
