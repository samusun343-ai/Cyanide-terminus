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
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

static void tg_read_string(uint64_t obj, const char *sel, char *out,
                           size_t outLen)
{
    if (outLen) out[0] = 0;
    if (!r_is_objc_ptr(obj) || !r_responds(obj, sel)) return;
    uint64_t value = r_msg2_main(obj, sel, 0, 0, 0, 0);
    if (r_is_objc_ptr(value)) r_read_nsstring(value, out, outLen);
}

static int tg_read_bool(uint64_t obj, const char *sel)
{
    if (!r_is_objc_ptr(obj) || !r_responds(obj, sel)) return -1;
    return (r_msg2_main(obj, sel, 0, 0, 0, 0) & 0xff) ? 1 : 0;
}

static long long tg_read_number(uint64_t obj, const char *sel)
{
    if (!r_is_objc_ptr(obj) || !r_responds(obj, sel)) return -1;
    uint64_t value = r_msg2_main(obj, sel, 0, 0, 0, 0);
    if (!r_is_objc_ptr(value) || !r_responds(value, "longLongValue"))
        return -1;
    return (long long)r_msg2_main(value, "longLongValue", 0, 0, 0, 0);
}

// One enumerated trash item, kept locally for the provider/search diff.
#define TG_MAX_ITEMS 512
typedef struct {
    char identifier[256];
    char domain[256];
} tg_item_ref;

// Enumerate one trash collection read-only: startObserving, poll until
// gathering settles (bounded), snapshot items, stopObserving. Logs one
// line per item (capped) and fills refs for the diff. Returns item count,
// or -1 when the collection could not be created.
static long long tg_enumerate_collection(uint64_t manager, const char *sel,
                                         const char *label,
                                         tg_item_ref *refs, int *refCount)
{
    *refCount = 0;
    if (!r_is_objc_ptr(manager) || !r_responds(manager, sel)) {
        printf("[TRASHGHOST] diag: %s unavailable (manager responds=0)\n",
               label);
        return -1;
    }
    // new* returns +1; released after stopObserving below.
    uint64_t collection = r_msg2_main(manager, sel, 0, 0, 0, 0);
    if (!r_is_objc_ptr(collection)) {
        printf("[TRASHGHOST] diag: %s collection=nil\n", label);
        return -1;
    }
    char clsName[128] = {0};
    uint64_t cls = r_msg2_main(collection, "class", 0, 0, 0, 0);
    tg_read_string(cls, "description", clsName, sizeof(clsName));
    if (r_responds(collection, "startObserving"))
        r_msg2_main(collection, "startObserving", 0, 0, 0, 0);
    // Gathering is async (daemon enumeration + Spotlight query). Poll
    // bounded: up to ~6s, stop early once not gathering and count stable.
    long long lastCount = -1;
    int stableRounds = 0;
    for (int i = 0; i < 60; i++) {
        usleep(100000);
        int gathering = tg_read_bool(collection, "isGathering");
        long long count = r_responds(collection, "numberOfItems")
            ? (long long)r_msg2_main(collection, "numberOfItems", 0, 0, 0, 0)
            : -1;
        if (count == lastCount && gathering == 0) {
            if (++stableRounds >= 2) break;
        } else {
            stableRounds = 0;
        }
        lastCount = count;
    }
    int gathering = tg_read_bool(collection, "isGathering");
    uint64_t items = r_msg2_main_retained(collection, "items");
    uint64_t count = 0;
    if (r_is_objc_ptr(items) && r_responds(items, "count"))
        count = r_msg2_main(items, "count", 0, 0, 0, 0);
    printf("[TRASHGHOST] diag: %s class=%s items=%llu gathering=%d\n",
           label, clsName[0] ? clsName : "?",
           (unsigned long long)count, gathering);
    for (uint64_t i = 0; i < count; i++) {
        uint64_t item = r_msg2_main(items, "objectAtIndex:", i, 0, 0, 0);
        if (!r_is_objc_ptr(item)) continue;
        char name[256], identifier[256], parent[256], domain[256], type[128];
        tg_read_string(item, "filename", name, sizeof(name));
        tg_read_string(item, "itemIdentifier", identifier, sizeof(identifier));
        tg_read_string(item, "parentItemIdentifier", parent, sizeof(parent));
        tg_read_string(item, "providerDomainID", domain, sizeof(domain));
        tg_read_string(item, "typeIdentifier", type, sizeof(type));
        if (*refCount < TG_MAX_ITEMS) {
            snprintf(refs[*refCount].identifier,
                     sizeof(refs[*refCount].identifier), "%s", identifier);
            snprintf(refs[*refCount].domain,
                     sizeof(refs[*refCount].domain), "%s", domain);
            (*refCount)++;
        }
        if (i < 128) {
            printf("[TRASHGHOST] diag: %s item[%llu] name=%s id=%s parent=%s "
                   "domain=%s type=%s trashed=%d downloaded=%d size=%lld "
                   "children=%lld\n",
                   label, (unsigned long long)i,
                   name[0] ? name : "?", identifier[0] ? identifier : "?",
                   parent[0] ? parent : "?", domain[0] ? domain : "?",
                   type[0] ? type : "?",
                   tg_read_bool(item, "isTrashed"),
                   tg_read_bool(item, "isDownloaded"),
                   tg_read_number(item, "documentSize"),
                   tg_read_number(item, "childItemCount"));
        }
    }
    if (count > 128)
        printf("[TRASHGHOST] diag: %s item log capped at 128 of %llu\n",
               label, (unsigned long long)count);
    if (r_is_objc_ptr(items)) r_release(items);
    if (r_responds(collection, "stopObserving"))
        r_msg2_main(collection, "stopObserving", 0, 0, 0, 0);
    r_release(collection);
    return (long long)count;
}

static bool tg_ref_contains(const tg_item_ref *refs, int count,
                            const tg_item_ref *needle)
{
    for (int i = 0; i < count; i++) {
        if (strcmp(refs[i].identifier, needle->identifier) == 0 &&
            strcmp(refs[i].domain, needle->domain) == 0)
            return true;
    }
    return false;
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

    // Repair entry points (existence only; nothing is called). These are
    // instance methods (24A446 FPDaemonConnection.h / FPItemManager.h):
    // checking them on the class object always answers NO, which is what
    // the first probe did. Check on the shared/default instances.
    uint64_t connection = 0;
    if (r_is_objc_ptr(connectionCls) &&
        r_responds(connectionCls, "sharedConnection"))
        connection = r_msg2_main(connectionCls, "sharedConnection",
                                 0, 0, 0, 0);
    printf("[TRASHGHOST] diag: FPDaemonConnection sharedConnection=0x%llx\n",
           (unsigned long long)connection);
    if (r_is_objc_ptr(connection)) {
        const char *sels[] = {
            "copyDatabaseForFPCKStartingAtPath:completionHandler:",
            "dumpDatabaseAt:fullDump:writeTo:completionHandler:",
            "forceIngestionForItemID:completionHandler:",
            "forceIngestionForItemIDs:completionHandler:",
            "runFPCKForDomainWithID:databasesBackupsPath:options:reason:completionHandler:",
            "spotlightReindexItemsWithIdentifiers:bundleID:protectionClass:completionHandler:",
            "spotlightReindexAllItemsForBundleID:protectionClass:completionHandler:",
            "waitForStabilizationOfDomainWithID:completionHandler:",
            NULL,
        };
        for (int i = 0; sels[i]; i++)
            printf("[TRASHGHOST] diag: FPDaemonConnection(instance) %s "
                   "responds=%d\n",
                   sels[i], r_responds(connection, sels[i]) ? 1 : 0);
    }
    uint64_t manager = 0;
    if (r_is_objc_ptr(managerCls) &&
        r_responds(managerCls, "defaultManager"))
        manager = r_msg2_main(managerCls, "defaultManager", 0, 0, 0, 0);
    printf("[TRASHGHOST] diag: FPItemManager defaultManager=0x%llx\n",
           (unsigned long long)manager);
    if (r_is_objc_ptr(manager)) {
        const char *sels[] = {
            "newTrashCollection", "newSearchTrashCollection",
            "trashCollectionForProviderDomain:", NULL,
        };
        for (int i = 0; sels[i]; i++)
            printf("[TRASHGHOST] diag: FPItemManager(instance) %s "
                   "responds=%d\n",
                   sels[i], r_responds(manager, sels[i]) ? 1 : 0);
    }

    // Ghost enumeration (read-only): provider trash union vs search
    // trash union. Search-only items are Spotlight-index ghost
    // candidates (type B); provider items need existence cross-check
    // before any ghost verdict. Nothing is changed.
    tg_item_ref *providerRefs = calloc(TG_MAX_ITEMS, sizeof(tg_item_ref));
    tg_item_ref *searchRefs = calloc(TG_MAX_ITEMS, sizeof(tg_item_ref));
    int providerRefCount = 0, searchRefCount = 0;
    long long providerItems = -1, searchItems = -1;
    if (providerRefs && searchRefs && r_is_objc_ptr(manager)) {
        providerItems = tg_enumerate_collection(
            manager, "newTrashCollection", "trash", providerRefs,
            &providerRefCount);
        searchItems = tg_enumerate_collection(
            manager, "newSearchTrashCollection", "searchTrash", searchRefs,
            &searchRefCount);
        int searchOnly = 0, providerOnly = 0;
        for (int i = 0; i < searchRefCount; i++) {
            if (!tg_ref_contains(providerRefs, providerRefCount,
                                 &searchRefs[i])) {
                searchOnly++;
                printf("[TRASHGHOST] diag: search-only candidate id=%s "
                       "domain=%s\n",
                       searchRefs[i].identifier, searchRefs[i].domain);
            }
        }
        for (int i = 0; i < providerRefCount; i++) {
            if (!tg_ref_contains(searchRefs, searchRefCount,
                                 &providerRefs[i]))
                providerOnly++;
        }
        printf("[TRASHGHOST] diag: verdict providerItems=%lld "
               "searchItems=%lld searchOnly=%d providerOnly=%d\n",
               providerItems, searchItems, searchOnly, providerOnly);
    }
    free(providerRefs);
    free(searchRefs);
    log_user("[TRASHGHOST] Scan done: %llu provider domain(s), "
             "trash items=%lld, search trash items=%lld, error=%s. "
             "Nothing was changed.\n",
             (unsigned long long)count, providerItems, searchItems,
             errorText[0] ? errorText : "(none)");
    return r_is_objc_ptr(domains) && providerItems >= 0;
}
