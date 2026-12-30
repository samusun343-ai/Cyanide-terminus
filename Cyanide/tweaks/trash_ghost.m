//
//  trash_ghost.m
//  Cyanide
//
//  See trash_ghost.h.
//

#import "trash_ghost.h"
#import "remote_objc.h"
#import "../LogTextView.h"
#import "../TaskRop/RemoteCall.h"

#import <stdio.h>
#import <string.h>

static void tg_read_string(uint64_t obj, const char *sel, char *out,
                           size_t outLen)
{
    if (outLen) out[0] = 0;
    if (!r_is_objc_ptr(obj) || !r_responds(obj, sel)) return;
    uint64_t value = r_msg2_main(obj, sel, 0, 0, 0, 0);
    if (r_is_objc_ptr(value)) r_read_nsstring(value, out, outLen);
}

bool trash_ghost_probe_in_session(void)
{
    uint64_t path = r_alloc_str(
        "/System/Library/Frameworks/FileProvider.framework/FileProvider");
    uint64_t handle = path
        ? r_dlsym_call(R_TIMEOUT, "dlopen", path, 2, 0, 0, 0, 0, 0, 0) : 0;
    if (path) r_free(path);
    printf("[TRASHGHOST] diag: dlopen FileProvider handle=0x%llx\n",
           (unsigned long long)handle);

    uint64_t domainCls = r_class("FPProviderDomain");
    uint64_t managerCls = r_class("FPItemManager");
    uint64_t connectionCls = r_class("FPDaemonConnection");
    printf("[TRASHGHOST] diag: FPProviderDomain=0x%llx FPItemManager=0x%llx "
           "FPDaemonConnection=0x%llx\n",
           (unsigned long long)domainCls, (unsigned long long)managerCls,
           (unsigned long long)connectionCls);
    if (!r_is_objc_ptr(domainCls) ||
        !r_responds(domainCls, "providerDomainsWithError:")) {
        log_user("[TRASHGHOST] FPProviderDomain unavailable; probe stopped. "
                 "Nothing was changed.\n");
        return false;
    }

    // NSError** out-param in remote memory: the error domain/code is
    // the entitlement verdict.
    uint64_t errSlot = r_dlsym_call(R_TIMEOUT, "calloc", 1, 8,
                                    0, 0, 0, 0, 0, 0);
    uint64_t domains = r_msg2_main(domainCls, "providerDomainsWithError:",
                                   errSlot, 0, 0, 0);
    uint64_t error = errSlot ? remote_read64(errSlot) : 0;
    char errorText[256] = {0};
    if (r_is_objc_ptr(error) && r_responds(error, "description")) {
        uint64_t desc = r_msg2_main(error, "description", 0, 0, 0, 0);
        if (r_is_objc_ptr(desc))
            r_read_nsstring(desc, errorText, sizeof(errorText));
    }
    uint64_t count = 0;
    if (r_is_objc_ptr(domains) && r_responds(domains, "count"))
        count = r_msg2_main(domains, "count", 0, 0, 0, 0);
    printf("[TRASHGHOST] diag: providerDomains count=%llu error=0x%llx %s\n",
           (unsigned long long)count, (unsigned long long)error, errorText);
    for (uint64_t i = 0; i < count && i < 64; i++) {
        uint64_t domain = r_msg2_main(domains, "objectAtIndex:", i, 0, 0, 0);
        if (!r_is_objc_ptr(domain)) continue;
        char name[128], purpose[128];
        tg_read_string(domain, "providerDisplayName", name, sizeof(name));
        tg_read_string(domain, "purposeIdentifier", purpose, sizeof(purpose));
        uint64_t inner = r_responds(domain, "domain")
            ? r_msg2_main(domain, "domain", 0, 0, 0, 0) : 0;
        char identifier[256];
        tg_read_string(inner, "identifier", identifier, sizeof(identifier));
        int enabled = -1, useFPFS = -1;
        if (r_responds(domain, "isEnabled"))
            enabled = (r_msg2_main(domain, "isEnabled", 0, 0, 0, 0) & 0xff) ? 1 : 0;
        if (r_responds(domain, "isUsingFPFS"))
            useFPFS = (r_msg2_main(domain, "isUsingFPFS", 0, 0, 0, 0) & 0xff) ? 1 : 0;
        printf("[TRASHGHOST] diag: domain[%llu] id=%s name=%s purpose=%s "
               "enabled=%d fpfs=%d\n",
               (unsigned long long)i, identifier[0] ? identifier : "?",
               name[0] ? name : "?", purpose[0] ? purpose : "?",
               enabled, useFPFS);
    }
    if (errSlot) r_dlsym_call(R_TIMEOUT, "free", errSlot, 0, 0, 0, 0, 0, 0, 0);

    // Repair entry points (existence only; nothing is called).
    if (r_is_objc_ptr(connectionCls)) {
        const char *sels[] = {
            "sharedConnection",
            "copyDatabaseForFPCKStartingAtPath:completionHandler:",
            "forceIngestionForItemID:completionHandler:",
            "runFPCKForDomainWithID:databasesBackupsPath:options:reason:completionHandler:",
            "spotlightReindexItemsWithIdentifiers:bundleID:protectionClass:completionHandler:",
            NULL,
        };
        for (int i = 0; sels[i]; i++)
            printf("[TRASHGHOST] diag: FPDaemonConnection %s responds=%d\n",
                   sels[i], r_responds(connectionCls, sels[i]) ? 1 : 0);
    }
    if (r_is_objc_ptr(managerCls)) {
        const char *sels[] = {
            "defaultManager", "newTrashCollection",
            "newSearchTrashCollection", NULL,
        };
        for (int i = 0; sels[i]; i++)
            printf("[TRASHGHOST] diag: FPItemManager %s responds=%d\n",
                   sels[i], r_responds(managerCls, sels[i]) ? 1 : 0);
    }
    log_user("[TRASHGHOST] Probe done: %llu provider domain(s), error=%s. "
             "Nothing was changed.\n",
             (unsigned long long)count,
             errorText[0] ? errorText : "(none)");
    return r_is_objc_ptr(domains);
}
