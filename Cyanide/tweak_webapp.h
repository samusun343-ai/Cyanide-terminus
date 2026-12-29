#pragma once

#import <Foundation/Foundation.h>

// Independent per-tweak mini-apps ("launcher" icons).
//
// Role split: Cyanide本体 creates the state that makes applying possible
// (kernel rw / RemoteCall session); each tweak icon is the applying side
// with its own name, icon and dedicated screen.
//
// Each tweak is packaged as a self-contained web app (metadata, settings
// UI definition, defaults, required capability) under
// Documents/TweakApps/<id>/ (index.html + manifest + icon), and placed on
// the Home Screen as a WebClip whose URL is cyanide://tweak/<id>. The icon
// survives reboot; opening it lands on that tweak's dedicated screen in
// Cyanide, where state recovery (re-apply after reboot) happens. Opening
// the link only navigates — applying still needs the in-app controls, so
// arbitrary web pages cannot apply tweaks.

typedef struct {
    const char *identifier;   // e.g. "gravitylite"
    const char *name;
    const char *symbolName;   // SF Symbol for the icon
    NSInteger section;        // SettingsSection
    NSString *enabledKey;
    const char *capability;   // e.g. "springboard-session"
} TweakWebAppInfo;

NSArray<NSDictionary *> *tweak_webapp_catalog(void);
NSDictionary *tweak_webapp_info_for_id(NSString *identifier);
// Generates/refreshes the offline package; returns its directory or nil.
NSString *tweak_webapp_generate_package(NSString *identifier, NSString **error);
// Installs the Home Screen WebClip (file-access route). Blocking: off main.
BOOL tweak_webapp_install_icon(NSString *identifier, NSString **error);
BOOL tweak_webapp_remove_icon(NSString *identifier, NSString **error);
BOOL tweak_webapp_icon_installed(NSString *identifier);
