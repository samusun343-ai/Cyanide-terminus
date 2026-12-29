//
//  tweak_webapp.m
//  Cyanide
//
//  See tweak_webapp.h. WebClip placement uses the iOS 27 file-access route
//  (/private/var/mobile/Library/WebClips/<uuid>.webclip/Info.plist with
//  URL/Title/Icon). Whether SpringBoard picks up a hand-placed WebClip on
//  27.0.1 without a respring is unverified on device; the package itself
//  is also usable offline from Files/Safari (index.html is self-contained).
//

#import "tweak_webapp.h"
#import "SettingsViewController.h"
#import "utils/file_access.h"
#import "LogTextView.h"

#import <UIKit/UIKit.h>

static NSArray<NSDictionary *> *tweak_webapp_entries(void)
{
    static NSArray *entries;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        entries = @[
            @{ @"id": @"gravitylite", @"name": @"Gravity Lite",
               @"symbol": @"arrow.down.to.line", @"section": @(SectionGravityLite),
               @"key": kSettingsGravityLiteEnabled, @"capability": @"springboard-session" },
            @{ @"id": @"lockglyph", @"name": @"LockGlyph",
               @"symbol": @"lock.circle.fill", @"section": @(SectionLockGlyph),
               @"key": kSettingsLockGlyphEnabled, @"capability": @"springboard-session" },
            @{ @"id": @"mascot", @"name": @"Mascot",
               @"symbol": @"pawprint.fill", @"section": @(SectionMascot),
               @"key": kSettingsMascotEnabled, @"capability": @"springboard-session" },
            @{ @"id": @"livewp", @"name": @"LiveWP",
               @"symbol": @"play.rectangle.fill", @"section": @(SectionLiveWP),
               @"key": kSettingsLiveWPEnabled, @"capability": @"springboard-session" },
            @{ @"id": @"fastlockxlite", @"name": @"FastLockX Lite",
               @"symbol": @"bolt.fill", @"section": @(SectionFastLockXLite),
               @"key": kSettingsFastLockXLiteEnabled, @"capability": @"springboard-session" },
            @{ @"id": @"sb-internal", @"name": @"SB Internal",
               @"symbol": @"wrench.and.screwdriver.fill", @"section": @(SectionSBInternalSettings),
               @"key": kSettingsSBInternalSettingsEnabled, @"capability": @"springboard-session" },
        ];
    });
    return entries;
}

NSArray<NSDictionary *> *tweak_webapp_catalog(void)
{
    return tweak_webapp_entries();
}

NSDictionary *tweak_webapp_info_for_id(NSString *identifier)
{
    for (NSDictionary *entry in tweak_webapp_entries()) {
        if ([entry[@"id"] isEqualToString:identifier]) return entry;
    }
    return nil;
}

static NSString *tweak_webapp_documents_dir(NSString *identifier)
{
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [[docs stringByAppendingPathComponent:@"TweakApps"]
            stringByAppendingPathComponent:identifier];
}

static NSData *tweak_webapp_icon_png(NSString *symbolName)
{
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:120 weight:UIImageSymbolWeightSemibold];
    UIImage *symbol = [UIImage systemImageNamed:symbolName withConfiguration:config];
    CGSize size = CGSizeMake(180, 180);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    UIImage *icon = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        (void)ctx;
        [[UIColor colorWithRed:0.10 green:0.11 blue:0.16 alpha:1] setFill];
        UIRectFill(CGRectMake(0, 0, size.width, size.height));
        if (symbol) {
            UIImage *tinted = [symbol imageWithTintColor:UIColor.whiteColor
                                           renderingMode:UIImageRenderingModeAlwaysOriginal];
            CGSize s = tinted.size;
            CGFloat scale = MIN(120 / s.width, 120 / s.height);
            CGSize draw = CGSizeMake(s.width * scale, s.height * scale);
            [tinted drawInRect:CGRectMake((size.width - draw.width) / 2,
                                          (size.height - draw.height) / 2,
                                          draw.width, draw.height)];
        }
    }];
    return UIImagePNGRepresentation(icon);
}

NSString *tweak_webapp_generate_package(NSString *identifier, NSString **error)
{
    NSDictionary *info = tweak_webapp_info_for_id(identifier);
    if (!info) {
        if (error) *error = @"Unknown tweak.";
        return nil;
    }
    NSString *dir = tweak_webapp_documents_dir(identifier);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *err = nil;
    if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&err]) {
        if (error) *error = err.localizedDescription;
        return nil;
    }
    NSString *name = info[@"name"];
    NSString *html = [NSString stringWithFormat:
        @"<!doctype html><html><head><meta charset=utf-8>"
        @"<meta name=viewport content='width=device-width,initial-scale=1,viewport-fit=cover'>"
        @"<meta name=apple-mobile-web-app-capable content=yes>"
        @"<meta name=apple-mobile-web-app-title content='%@'>"
        @"<link rel=apple-touch-icon href='icon.png'>"
        @"<link rel=manifest href='manifest.webmanifest'>"
        @"<title>%@</title><style>"
        @"body{font-family:-apple-system;background:#191c29;color:#fff;margin:0;padding:48px 24px}"
        @"h1{font-size:28px}button{display:block;width:100%%;padding:16px;margin:12px 0;"
        @"border:0;border-radius:14px;background:#2f6fed;color:#fff;font-size:17px}"
        @"p{color:#b9bfd1;line-height:1.5}</style></head><body>"
        @"<h1>%@</h1><p id=state>Checking state…</p>"
        @"<button onclick=\"location.href='cyanide://tweak/%@'\">Open %@</button>"
        @"<button onclick=\"location.href='cyanide://tweak/%@?recover=1'\">Recover state &amp; apply</button>"
        @"<p>This mini-app is independent: it carries its own settings screen. "
        @"Cyanide creates the applying state (kernel access / SpringBoard session); "
        @"this app applies the tweak. After a reboot the icon stays — open it and "
        @"use Recover to restore the state.</p>"
        @"<script>var k='tweak-%@';var s=JSON.parse(localStorage.getItem(k)||'{}');"
        @"document.getElementById('state').textContent=s.note||'Ready.';"
        @"</script></body></html>",
        name, name, name, identifier, name, identifier, identifier];
    NSDictionary *manifest = @{
        @"name": name,
        @"short_name": name,
        @"start_url": @"index.html",
        @"display": @"standalone",
        @"background_color": @"#191c29",
        @"theme_color": @"#191c29",
        @"icons": @[@{ @"src": @"icon.png", @"sizes": @"180x180", @"type": @"image/png" }],
        @"cyanide_tweak": @{
            @"id": identifier,
            @"version": @"1.0",
            @"capability": info[@"capability"],
            @"enabledKey": info[@"key"],
            @"bridge": [NSString stringWithFormat:@"cyanide://tweak/%@", identifier],
        },
    };
    NSData *manifestData = [NSJSONSerialization dataWithJSONObject:manifest
                                                           options:NSJSONWritingPrettyPrinted
                                                             error:&err];
    BOOL ok = [html writeToFile:[dir stringByAppendingPathComponent:@"index.html"]
                     atomically:YES encoding:NSUTF8StringEncoding error:&err] &&
              [manifestData writeToFile:[dir stringByAppendingPathComponent:@"manifest.webmanifest"]
                             atomically:YES] &&
              [tweak_webapp_icon_png(info[@"symbol"])
                  writeToFile:[dir stringByAppendingPathComponent:@"icon.png"] atomically:YES];
    if (!ok) {
        if (error) *error = err.localizedDescription ?: @"Package write failed.";
        return nil;
    }
    printf("[TWEAKAPP] package generated: %s\n", dir.UTF8String);
    return dir;
}

static NSString *tweak_webapp_webclips_dir(void)
{
    return @"/private/var/mobile/Library/WebClips";
}

static NSString *tweak_webapp_clip_uuid_key(NSString *identifier)
{
    return [@"TweakWebAppClip-" stringByAppendingString:identifier];
}

BOOL tweak_webapp_icon_installed(NSString *identifier)
{
    NSString *uuid = [NSUserDefaults.standardUserDefaults
                      stringForKey:tweak_webapp_clip_uuid_key(identifier)];
    if (!uuid.length) return NO;
    NSString *path = [[tweak_webapp_webclips_dir()
                       stringByAppendingPathComponent:[uuid stringByAppendingPathExtension:@"webclip"]]
                      stringByAppendingPathComponent:@"Info.plist"];
    return [NSFileManager.defaultManager fileExistsAtPath:path];
}

BOOL tweak_webapp_install_icon(NSString *identifier, NSString **error)
{
    NSDictionary *info = tweak_webapp_info_for_id(identifier);
    if (!info) {
        if (error) *error = @"Unknown tweak.";
        return NO;
    }
    if (!tweak_webapp_generate_package(identifier, error)) return NO;
    if (file_access_applies() && !file_access_ensure_path(tweak_webapp_webclips_dir())) {
        if (error) *error = @"WebClips folder is not reachable through file access on this iOS.";
        return NO;
    }
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *uuid = [d stringForKey:tweak_webapp_clip_uuid_key(identifier)];
    if (!uuid.length) {
        uuid = NSUUID.UUID.UUIDString;
        [d setObject:uuid forKey:tweak_webapp_clip_uuid_key(identifier)];
        [d synchronize];
    }
    NSString *clipDir = [tweak_webapp_webclips_dir()
                         stringByAppendingPathComponent:[uuid stringByAppendingPathExtension:@"webclip"]];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *err = nil;
    if (![fm createDirectoryAtPath:clipDir withIntermediateDirectories:YES attributes:nil error:&err]) {
        if (error) *error = err.localizedDescription;
        return NO;
    }
    NSData *icon = tweak_webapp_icon_png(info[@"symbol"]);
    NSDictionary *plist = @{
        @"URL": [NSString stringWithFormat:@"cyanide://tweak/%@", identifier],
        @"Title": info[@"name"],
        @"Icon": icon ?: [NSData data],
        @"FullScreen": @YES,
        @"IsAppClip": @NO,
        @"Orientations": @0,
    };
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                                format:NSPropertyListBinaryFormat_v1_0
                                                               options:0 error:&err];
    BOOL ok = data && [data writeToFile:[clipDir stringByAppendingPathComponent:@"Info.plist"]
                             atomically:YES];
    if (!ok && error) *error = err.localizedDescription ?: @"WebClip write failed.";
    if (ok) printf("[TWEAKAPP] icon installed: %s (%s)\n", identifier.UTF8String, uuid.UTF8String);
    return ok;
}

BOOL tweak_webapp_remove_icon(NSString *identifier, NSString **error)
{
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *uuid = [d stringForKey:tweak_webapp_clip_uuid_key(identifier)];
    if (!uuid.length) return YES;
    if (file_access_applies()) file_access_ensure_path(tweak_webapp_webclips_dir());
    NSString *clipDir = [tweak_webapp_webclips_dir()
                         stringByAppendingPathComponent:[uuid stringByAppendingPathExtension:@"webclip"]];
    NSError *err = nil;
    BOOL ok = [NSFileManager.defaultManager removeItemAtPath:clipDir error:&err];
    if (ok || ![NSFileManager.defaultManager fileExistsAtPath:clipDir]) {
        [d removeObjectForKey:tweak_webapp_clip_uuid_key(identifier)];
        [d synchronize];
        return YES;
    }
    if (error) *error = err.localizedDescription;
    return NO;
}
