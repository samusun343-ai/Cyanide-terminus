//
//  hide_home_bar.m
//  Cyanide
//

#include "hide_home_bar.h"
#include "../utils/file.h"
#import "../LogTextView.h"
#import <Foundation/Foundation.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <unistd.h>

static NSString * const kHideHomeBarMaterialKitAssets =
    @"/System/Library/PrivateFrameworks/MaterialKit.framework/Assets.car";

static NSTimeInterval hide_home_bar_boot_epoch(void)
{
    struct timeval boottime;
    size_t len = sizeof(boottime);
    memset(&boottime, 0, sizeof(boottime));
    if (sysctlbyname("kern.boottime", &boottime, &len, NULL, 0) == 0 &&
        boottime.tv_sec > 0) {
        return (NSTimeInterval)boottime.tv_sec;
    }
    return [[NSDate date] timeIntervalSince1970] -
           [[NSProcessInfo processInfo] systemUptime];
}

static NSString *hide_home_bar_backup_path(void)
{
    NSString *docs = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return docs.length
        ? [docs stringByAppendingPathComponent:@"HideHomeBarAssetsPage0.bak"]
        : nil;
}

static NSString *hide_home_bar_backup_meta_path(void)
{
    NSString *backup = hide_home_bar_backup_path();
    return backup ? [backup stringByAppendingString:@".plist"] : nil;
}

// Read page 0 as it currently sits in the page cache (stock, or zeroed).
static NSData *hide_home_bar_read_page0(unsigned long long *fileSizeOut)
{
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:
                            kHideHomeBarMaterialKitAssets];
    if (!fh) return nil;
    NSData *page = nil;
    @try {
        unsigned long long fileSize = [fh seekToEndOfFile];
        if (fileSizeOut) *fileSizeOut = fileSize;
        [fh seekToFileOffset:0];
        NSUInteger want = (NSUInteger)MIN((unsigned long long)getpagesize(),
                                          fileSize);
        page = want ? [fh readDataOfLength:want] : nil;
        if (page.length != want) page = nil;
    } @catch (NSException *e) {
        page = nil;
    }
    [fh closeFile];
    return page;
}

static BOOL hide_home_bar_page_is_zero(NSData *page)
{
    const unsigned char *bytes = page.bytes;
    for (NSUInteger i = 0; i < page.length; i++) {
        if (bytes[i] != 0) return NO;
    }
    return page.length > 0;
}

// A backup is only trustworthy for the boot that captured it, for the
// same file size and page size: after a reboot the page cache is stock
// again, and an OS update may have replaced the asset catalog.
// requireCurrent: also compare against the live file. The pre-flight
// check runs before kernel access/sandbox escape, where reading the
// system asset may be blocked, so it only validates the backup itself;
// restore re-validates against the live file before writing.
static NSData *hide_home_bar_valid_backup(BOOL requireCurrent)
{
    NSString *backupPath = hide_home_bar_backup_path();
    NSString *metaPath = hide_home_bar_backup_meta_path();
    if (!backupPath || !metaPath) return nil;
    NSDictionary *meta = [NSDictionary dictionaryWithContentsOfFile:metaPath];
    NSData *backup = [NSData dataWithContentsOfFile:backupPath];
    if (![meta isKindOfClass:NSDictionary.class] || backup.length == 0) {
        return nil;
    }
    if (hide_home_bar_page_is_zero(backup)) return nil;
    NSTimeInterval boot = [meta[@"boot"] doubleValue];
    if (boot <= 0 || fabs(hide_home_bar_boot_epoch() - boot) > 120.0) {
        return nil;
    }
    if ([meta[@"pageSize"] unsignedLongLongValue] !=
            (unsigned long long)getpagesize() ||
        backup.length > (NSUInteger)getpagesize()) {
        return nil;
    }
    if (requireCurrent) {
        unsigned long long fileSize = 0;
        NSData *current = hide_home_bar_read_page0(&fileSize);
        if (!current || fileSize != [meta[@"fileSize"] unsignedLongLongValue] ||
            current.length != backup.length) {
            return nil;
        }
    }
    return backup;
}

bool hide_home_bar_has_restorable_backup(void)
{
    return hide_home_bar_valid_backup(NO) != nil;
}

static void hide_home_bar_discard_backup(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *backupPath = hide_home_bar_backup_path();
    NSString *metaPath = hide_home_bar_backup_meta_path();
    if (backupPath) [fm removeItemAtPath:backupPath error:nil];
    if (metaPath) [fm removeItemAtPath:metaPath error:nil];
}

// Save the stock page before zeroing it. Returns NO when the page is
// already zeroed and no same-boot backup exists (restore will then need
// a reboot); apply still proceeds, matching the previous behaviour.
static BOOL hide_home_bar_capture_backup(void)
{
    unsigned long long fileSize = 0;
    NSData *page = hide_home_bar_read_page0(&fileSize);
    if (!page) {
        log_user("[HOME BAR] Could not read the MaterialKit asset page to back it up; restore will need a reboot.\n");
        return NO;
    }
    if (hide_home_bar_page_is_zero(page)) {
        if (hide_home_bar_valid_backup(YES)) return YES;
        // Zeroed by someone else / an older build: any stale backup is
        // from another boot and must not be written back.
        hide_home_bar_discard_backup();
        log_user("[HOME BAR] Asset page is already zeroed with no backup from this boot; restore will need a reboot.\n");
        return NO;
    }
    NSString *backupPath = hide_home_bar_backup_path();
    NSString *metaPath = hide_home_bar_backup_meta_path();
    NSDictionary *meta = @{
        @"boot": @(hide_home_bar_boot_epoch()),
        @"fileSize": @(fileSize),
        @"pageSize": @((unsigned long long)getpagesize()),
    };
    if (!backupPath || !metaPath ||
        ![page writeToFile:backupPath atomically:YES] ||
        ![meta writeToFile:metaPath atomically:YES]) {
        hide_home_bar_discard_backup();
        log_user("[HOME BAR] Could not save the asset page backup; restore will need a reboot.\n");
        return NO;
    }
    return YES;
}

bool hide_home_bar_apply(void)
{
    hide_home_bar_capture_backup();
    log_user("[HOME BAR] Zeroing MaterialKit Assets.car page using stable file-page zeroing.\n");
    int rc = zero_system_file_page(kHideHomeBarMaterialKitAssets.UTF8String, 0);
    if (rc == 0) {
        log_user("[OK] Home bar asset page zeroed. Respring to refresh SpringBoard assets.\n");
        return true;
    }

    log_user("[FAIL] Hide Home Bar did not zero the MaterialKit asset page.\n");
    return false;
}

bool hide_home_bar_restore(void)
{
    NSData *backup = hide_home_bar_valid_backup(YES);
    if (!backup) {
        // The zeroed page survives respring, so claiming a queued
        // restore here would leave the bar hidden while the UI says it
        // is back. Only a reboot (or a same-boot backup) restores it.
        log_user("[HOME BAR] No backup of the original asset page from this boot; reboot to restore the home bar.\n");
        return false;
    }
    log_user("[HOME BAR] Writing the original MaterialKit Assets.car page back.\n");
    int rc = write_system_file_page(kHideHomeBarMaterialKitAssets.UTF8String,
                                    0, backup.bytes, backup.length);
    if (rc != 0) {
        log_user("[FAIL] Home Bar restore did not write the original asset page back.\n");
        return false;
    }
    hide_home_bar_discard_backup();
    log_user("[OK] Original home bar asset page restored. Respring to reload the stock home bar assets.\n");
    return true;
}
