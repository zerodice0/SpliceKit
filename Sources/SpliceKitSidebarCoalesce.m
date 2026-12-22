//
//  SpliceKitSidebarCoalesce.m
//  Cache the two functions that dominate scroll time in the Effects browser
//  category sidebar.
//
//  How we found these
//  ------------------
//  `sample` on the FCP process during a live scroll of the Effects category
//  sidebar shows the following hot path on the main thread:
//
//    NSScrollView _handleBoundsChangeForSubview:
//    → NSTableView prepareContentInRect:
//    → NSTableRowData updateVisibleRowViews
//    → NSTableRowData _addViewToRowView:atColumn:row:
//    → NSTableView makeViewForTableColumn:row:
//    → -[FFEffectBrowserSidebar tableView:viewForTableColumn:row:]
//    → -[FFBKEffectLibraryFolder items]                         ← 85% of cell work
//       → +[FFEffect userVisibleEffectIDs]                       ← ~30%
//          → +[FFEffect adjustEffectIDForObsoleteEffects:]       ← mostly bsearch +
//            CFStringCompareWithOptionsAndLocale on ~1954 entries
//
//  Every row vended during scroll triggers a full filter pass over the effect
//  registry. With a large install (1954 effects in this sample) that's
//  thousands of string comparisons per scroll frame on the main thread.
//
//  Fix
//  ---
//  1. `+[FFEffect userVisibleEffectIDs]` returns a conceptually static list —
//     it only changes when the effect registry changes (plugin load/unload).
//     Cache the result at class scope and invalidate it on effect registry
//     notifications.
//
//  2. `-[FFBKEffectLibraryFolder items]` filters `userVisibleEffectIDs` by
//     the folder's effect type + genre. Cache per-folder via associated
//     object so each category row answers in O(1) on repeat calls.
//
//  Both caches are invalidated when any FFEffect registry notification fires.
//  The cache is shipped behind the `effectsSidebarItemsCache` bridge option
//  so it can be turned off without recompiling.
//

#import "SpliceKit.h"
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString * const kEffectsSidebarItemsCacheKey = @"SpliceKitEffectsSidebarItemsCache";

static BOOL sCacheInstalled = NO;
static BOOL sFolderItemsSwizzled = NO;
static IMP sOrigUserVisibleEffectIDs = NULL;
static IMP sOrigFolderItems = NULL;
static id sInvalidationObserver;
static NSMutableDictionary<NSString *, NSNumber *> *sNotificationClassification;

static NSObject *SpliceKit_effectsSidebarLock(void) {
    static NSObject *lock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ lock = [NSObject new]; });
    return lock;
}

// Class-level cache for +[FFEffect userVisibleEffectIDs]. Returns a stable
// NSArray until the effect registry changes.
static NSArray *sCachedUserVisibleEffectIDs = nil;

// Per-instance cache for -[FFBKEffectLibraryFolder items]. Stored as an
// associated object on each folder. Invalidated by bumping a generation
// counter — folders whose cached generation != the current one recompute
// on next access.
static NSUInteger sCacheGeneration = 0;
static void * const kFolderItemsCacheKey = (void *)&kFolderItemsCacheKey;
static void * const kFolderItemsCacheGenKey = (void *)&kFolderItemsCacheGenKey;

static void SpliceKit_effectsSidebarInvalidateCaches(void) {
    sCachedUserVisibleEffectIDs = nil;
    // Bumping the generation means every folder's stored cache is stale
    // without us having to iterate them.
    sCacheGeneration++;
}

// ---- Swizzles ----

static id SpliceKit_swizzled_userVisibleEffectIDs(Class self_, SEL _cmd) {
    NSObject *lock = SpliceKit_effectsSidebarLock();
    IMP original;
    NSUInteger generation;
    @synchronized (lock) {
        if (sCachedUserVisibleEffectIDs) return sCachedUserVisibleEffectIDs;
        original = sOrigUserVisibleEffectIDs;
        generation = sCacheGeneration;
    }

    // Flexo may post notifications while computing the list.
    NSArray *result = ((id (*)(Class, SEL))original)(self_, _cmd);
    @synchronized (lock) {
        if (sCacheInstalled && generation == sCacheGeneration) sCachedUserVisibleEffectIDs = result;
    }
    return result;
}

static id SpliceKit_swizzled_folderItems(id self_, SEL _cmd) {
    NSObject *lock = SpliceKit_effectsSidebarLock();
    IMP original;
    NSUInteger generation;
    @synchronized (lock) {
        generation = sCacheGeneration;
        NSNumber *storedGen = objc_getAssociatedObject(self_, kFolderItemsCacheGenKey);
        if (storedGen && storedGen.unsignedIntegerValue == generation) {
            NSArray *cached = objc_getAssociatedObject(self_, kFolderItemsCacheKey);
            if (cached) return cached;
        }
        original = sOrigFolderItems;
    }

    NSArray *result = ((id (*)(id, SEL))original)(self_, _cmd);
    @synchronized (lock) {
        if (sCacheInstalled && generation == sCacheGeneration) {
            objc_setAssociatedObject(self_, kFolderItemsCacheKey, result, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(self_, kFolderItemsCacheGenKey, @(generation), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    return result;
}

// ---- Invalidation ----

static void SpliceKit_effectsSidebarInstallInvalidation(void) {
    // Flexo exposes registry Changed/Removed notifications, but other effect
    // modules may post additional names. Memoize both outcomes of the existing
    // conservative predicate rather than scanning every notification's name.
    if (!sNotificationClassification) sNotificationClassification = [NSMutableDictionary dictionary];
    sInvalidationObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:nil object:nil queue:nil usingBlock:^(NSNotification *note) {
        NSString *name = note.name;
        @synchronized (SpliceKit_effectsSidebarLock()) {
            if (!sCacheInstalled) return;
            NSNumber *invalidates = sNotificationClassification[name];
            if (!invalidates) {
                invalidates = @([name containsString:@"Effect"] &&
                    ([name containsString:@"Registry"] || [name containsString:@"Changed"] ||
                     [name containsString:@"Registered"]));
                sNotificationClassification[name] = invalidates;
            }
            if (invalidates.boolValue) SpliceKit_effectsSidebarInvalidateCaches();
        }
    }];
}

// ---- Install / remove ----

void SpliceKit_installSidebarCoalesceLiveScroll(void) {
    @synchronized (SpliceKit_effectsSidebarLock()) {
        if (sCacheInstalled) return;

        Class effectCls = objc_getClass("FFEffect");
        Class folderCls = objc_getClass("FFBKEffectLibraryFolder");
        if (!effectCls || !folderCls) {
            SpliceKit_log(@"[EffectsSidebarCache] FFEffect/FFBKEffectLibraryFolder not found — skip");
            return;
        }

        Method userVisibleMethod = class_getClassMethod(effectCls, @selector(userVisibleEffectIDs));
        if (userVisibleMethod) {
            sOrigUserVisibleEffectIDs = method_setImplementation(
                userVisibleMethod, (IMP)SpliceKit_swizzled_userVisibleEffectIDs);
        }
        IMP folderOriginal = SpliceKit_swizzleMethod(folderCls, @selector(items), (IMP)SpliceKit_swizzled_folderItems);
        if (folderOriginal) sOrigFolderItems = folderOriginal;
        sFolderItemsSwizzled = folderOriginal != NULL;
        if (!userVisibleMethod && !sFolderItemsSwizzled) return;

        SpliceKit_effectsSidebarInstallInvalidation();
        sCacheInstalled = YES;
    }
    SpliceKit_log(@"[EffectsSidebarCache] Installed — sidebar items/userVisibleEffectIDs cached");
}

void SpliceKit_removeSidebarCoalesceLiveScroll(void) {
    id observer;
    @synchronized (SpliceKit_effectsSidebarLock()) {
        if (!sCacheInstalled) return;
        sCacheInstalled = NO;
        SpliceKit_effectsSidebarInvalidateCaches();
        observer = sInvalidationObserver;
        sInvalidationObserver = nil;

        Class effectCls = objc_getClass("FFEffect");
        if (effectCls && sOrigUserVisibleEffectIDs) {
            Method m = class_getClassMethod(effectCls, @selector(userVisibleEffectIDs));
            if (m) method_setImplementation(m, sOrigUserVisibleEffectIDs);
        }
        if (sFolderItemsSwizzled) {
            SpliceKit_unswizzleMethod(objc_getClass("FFBKEffectLibraryFolder"), @selector(items));
            sFolderItemsSwizzled = NO;
        }
        // Keep the original IMPs for swizzle calls already in flight.
    }
    [[NSNotificationCenter defaultCenter] removeObserver:observer];
    SpliceKit_log(@"[EffectsSidebarCache] Removed");
}

void SpliceKit_setSidebarCoalesceLiveScrollEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled
                                            forKey:kEffectsSidebarItemsCacheKey];
    if (enabled) {
        SpliceKit_installSidebarCoalesceLiveScroll();
    } else {
        SpliceKit_removeSidebarCoalesceLiveScroll();
    }
}

BOOL SpliceKit_isSidebarCoalesceLiveScrollEnabled(void) {
    NSNumber *n = [[NSUserDefaults standardUserDefaults]
                   objectForKey:kEffectsSidebarItemsCacheKey];
    if (!n) return YES; // Default ON
    return [n boolValue];
}
