#import "SpliceKit.h"
#import "SpliceKitTemplateCache.h"
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <string.h>
#include <time.h>

#if __arm64__
#define SPLICEKIT_OBJC_BOOL "B"
static const uint8_t sMotionUUID[16] = {
    0xc2, 0xc1, 0xcc, 0x5e, 0xdf, 0xac, 0x30, 0x35, 0xb4, 0x79, 0x33, 0xf4, 0xe4, 0x9f, 0x94, 0x78,
};
static const uintptr_t sAttributeReturnOffset = 0x4cd4 - 0x4a24;
#elif __x86_64__
#define SPLICEKIT_OBJC_BOOL "c"
static const uint8_t sMotionUUID[16] = {
    0xb3, 0x83, 0x84, 0x56, 0x2f, 0x78, 0x3d, 0x0a, 0xb9, 0x26, 0x80, 0x31, 0xe3, 0xfe, 0x04, 0x21,
};
static const uintptr_t sAttributeReturnOffset = 0x5ec7 - 0x5b86;
#endif

typedef void (*SpliceKitRegisterIMP)(id, SEL, NSBundle *, NSString *);
typedef void (*SpliceKitScanIMP)(id, SEL, NSString *, int, BOOL, id, id, id, unsigned int);
typedef BOOL (*SpliceKitBundleExtensionIMP)(Class, SEL, NSString *);

typedef struct {
    SpliceKitTemplateIndex *index;
    NSFileManager *manager;
    NSString *path;
    BOOL (^predicate)(NSString *);
    BOOL enumerated;
} SpliceKitTemplateScanScope;

static _Thread_local SpliceKitTemplateScanScope *sTemplateScope;
static os_unfair_lock sTemplateLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, SpliceKitTemplatePrefetch *> *sPrefetch;
static NSString *sMotionBundlePath;
static NSFileManager *sTemplateManager;
static unsigned int sFileManagerUsers;
static _Atomic(IMP) sRegisterOriginal, sScanOriginal;
static Method sRegisterMethod;
static SpliceKitBundleExtensionIMP sBundleExtension;
static Class sMotionBundleClass;
static SEL sBundleExtensionSelector;
static void *sAttributeCaller;
static NSString *sTemplateCacheDirectory, *sUserTemplatesPath;
static NSString *const sSystemTemplatesPath = @"/Library/Application Support/Final Cut Pro/Templates.localized";
static SEL sRescanSelector;

typedef struct {
    NSString *path;
    SpliceKitTemplateIndex *index;
    NSUInteger rescanGeneration;
} SpliceKitCachedRoot;

static SpliceKitCachedRoot sCachedUserRoot, sCachedSystemRoot;

typedef struct {
    const char *name;
    const char *types;
    Method method;
    IMP replacement;
    _Atomic(IMP) original;
} SpliceKitFileManagerHook;

static NSDirectoryEnumerator *SpliceKit_scanEnumerator(NSFileManager *self, SEL cmd, NSString *path);
static NSString *SpliceKit_scanDisplayName(NSFileManager *self, SEL cmd, NSString *path);
static NSDictionary *SpliceKit_scanAttributes(NSFileManager *self, SEL cmd, NSString *path, NSError **error);
static BOOL SpliceKit_scanExists(NSFileManager *self, SEL cmd, NSString *path);

static SpliceKitFileManagerHook sEnumHook = {
    .name = "enumeratorAtPath:", .types = "@24@0:8@16", .replacement = (IMP)SpliceKit_scanEnumerator,
};
static SpliceKitFileManagerHook sNameHook = {
    .name = "displayNameAtPath:", .types = "@24@0:8@16", .replacement = (IMP)SpliceKit_scanDisplayName,
};
static SpliceKitFileManagerHook sAttrsHook = {
    .name = "attributesOfItemAtPath:error:", .types = "@32@0:8@16^@24", .replacement = (IMP)SpliceKit_scanAttributes,
};
static SpliceKitFileManagerHook sExistsHook = {
    .name = "fileExistsAtPath:", .types = SPLICEKIT_OBJC_BOOL "24@0:8@16", .replacement = (IMP)SpliceKit_scanExists,
};
static SpliceKitFileManagerHook *const sFileHooks[] = { &sEnumHook, &sNameHook, &sAttrsHook, &sExistsHook };

static NSDirectoryEnumerator *SpliceKit_scanEnumerator(NSFileManager *self, SEL cmd, NSString *path) {
    SpliceKitTemplateScanScope *scope = sTemplateScope;
    if (scope && self == scope->manager && !scope->enumerated && [path isEqualToString:scope->path]) {
        scope->enumerated = YES;
        return [scope->index enumeratorPassing:scope->predicate];
    }
    return ((id (*)(id, SEL, NSString *))atomic_load(&sEnumHook.original))(self, cmd, path);
}

static NSString *SpliceKit_scanDisplayName(NSFileManager *self, SEL cmd, NSString *path) {
    SpliceKitTemplateScanScope *scope = sTemplateScope;
    if (scope && self == scope->manager) {
        NSString *name = [scope->index displayNameAtPath:path];
        if (name) return name;
    }
    return ((id (*)(id, SEL, NSString *))atomic_load(&sNameHook.original))(self, cmd, path);
}

static NSDictionary *SpliceKit_scanAttributes(NSFileManager *self, SEL cmd, NSString *path, NSError **error) {
    SpliceKitTemplateScanScope *scope = sTemplateScope;
    if (scope && self == scope->manager && !error && __builtin_return_address(0) == sAttributeCaller) {
        NSDate *mtime = [scope->index modificationDateAtPath:path];
        // The audited scanTemplateAtRelPath call reads only NSFileModificationDate.
        // Nested callers still get Foundation's full dictionary.
        if (mtime) return @{ NSFileModificationDate: mtime };
    }
    return ((id (*)(id, SEL, NSString *, NSError **))atomic_load(&sAttrsHook.original))(self, cmd, path, error);
}

static BOOL SpliceKit_scanExists(NSFileManager *self, SEL cmd, NSString *path) {
    SpliceKitTemplateScanScope *scope = sTemplateScope;
    if (scope && self == scope->manager) {
        SpliceKitTemplateAnswer answer = [scope->index existsAtPath:path];
        if (answer != SpliceKitTemplateUnknown) return answer == SpliceKitTemplateYes;
    }
    return ((BOOL (*)(id, SEL, NSString *))atomic_load(&sExistsHook.original))(self, cmd, path);
}

static Method SpliceKit_checkedMethod(Class cls, SEL selector, BOOL isClass, const char *types) {
    if (!cls) return NULL;
    Method method = isClass ? class_getClassMethod(cls, selector) : class_getInstanceMethod(cls, selector);
    const char *encoding = method ? method_getTypeEncoding(method) : NULL;
    return encoding && !strcmp(encoding, types) ? method : NULL;
}

static BOOL SpliceKit_prepareFileManagerHooks(void) {
    NSFileManager *manager = NSFileManager.defaultManager;
    Class concreteClass = object_getClass(manager);
    for (NSUInteger i = 0; i < sizeof(sFileHooks) / sizeof(*sFileHooks); ++i) {
        SpliceKitFileManagerHook *hook = sFileHooks[i];
        SEL sel = sel_registerName(hook->name);
        Method method = SpliceKit_checkedMethod(NSFileManager.class, sel, NO, hook->types);
        if (!method || class_getInstanceMethod(concreteClass, sel) != method) return NO;
        hook->method = method;
        atomic_store(&hook->original, method_getImplementation(method));
    }
    sTemplateManager = manager;
    return YES;
}

static BOOL SpliceKit_beginFileManagerHooks(void) {
    os_unfair_lock_lock(&sTemplateLock);
    if (sFileManagerUsers == 0) {
        for (NSUInteger i = 0; i < sizeof(sFileHooks) / sizeof(*sFileHooks); ++i) {
            SpliceKitFileManagerHook *hook = sFileHooks[i];
            if (method_getImplementation(hook->method) != atomic_load(&hook->original)) {
                os_unfair_lock_unlock(&sTemplateLock);
                return NO;
            }
        }
        for (NSUInteger i = 0; i < sizeof(sFileHooks) / sizeof(*sFileHooks); ++i) {
            SpliceKitFileManagerHook *hook = sFileHooks[i];
            method_setImplementation(hook->method, hook->replacement);
        }
    }
    ++sFileManagerUsers;
    os_unfair_lock_unlock(&sTemplateLock);
    return YES;
}

static void SpliceKit_endFileManagerHooks(void) {
    os_unfair_lock_lock(&sTemplateLock);
    if (--sFileManagerUsers == 0) {
        for (NSUInteger i = 0; i < sizeof(sFileHooks) / sizeof(*sFileHooks); ++i) {
            SpliceKitFileManagerHook *hook = sFileHooks[i];
            if (method_getImplementation(hook->method) == hook->replacement) {
                method_setImplementation(hook->method, atomic_load(&hook->original));
            }
        }
    }
    os_unfair_lock_unlock(&sTemplateLock);
}

static SpliceKitTemplatePrefetch *SpliceKit_takePrefetch(NSString *path) {
    if (!path) return nil;
    os_unfair_lock_lock(&sTemplateLock);
    SpliceKitTemplatePrefetch *pending = sPrefetch[path];
    [sPrefetch removeObjectForKey:path];
    os_unfair_lock_unlock(&sTemplateLock);
    return pending;
}

static SpliceKitCachedRoot *SpliceKit_watchedRoot(int location, NSString *path) {
    if (location == 1 && [path isEqualToString:sUserTemplatesPath]) return &sCachedUserRoot;
    if (location == 2 && [path isEqualToString:sSystemTemplatesPath]) return &sCachedSystemRoot;
    return NULL;
}

static BOOL (^SpliceKit_bundleExtensionFilter(void))(NSString *) {
    NSMutableDictionary<NSString *, NSNumber *> *extensions = [NSMutableDictionary dictionary];
    return ^BOOL(NSString *extension) {
        NSNumber *valid = extensions[extension];
        if (!valid) {
            valid = @(sBundleExtension(sMotionBundleClass, sBundleExtensionSelector, extension));
            extensions[extension] = valid;
        }
        return valid.boolValue;
    };
}

static BOOL SpliceKit_cachedRootChanged(SpliceKitCachedRoot root, BOOL (^isBundle)(NSString *)) {
    if (!root.index) return NO;
    SpliceKitTemplateIndex *fresh = [SpliceKitTemplateIndex buildAtPath:root.path background:YES reason:NULL];
    return !fresh || ![root.index matchesTemplatesInIndex:fresh bundleExtension:isBundle];
}

static void SpliceKit_recheckCachedRoots(void) {
    os_unfair_lock_lock(&sTemplateLock);
    SpliceKitCachedRoot user = sCachedUserRoot, system = sCachedSystemRoot;
    sCachedUserRoot.index = sCachedSystemRoot.index = nil;
    sCachedUserRoot.path = sCachedSystemRoot.path = nil;
    os_unfair_lock_unlock(&sTemplateLock);
    if (!user.index && !system.index) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            BOOL userChanged = SpliceKit_cachedRootChanged(user, user.index ? SpliceKit_bundleExtensionFilter() : nil);
            BOOL systemChanged = SpliceKit_cachedRootChanged(system, nil);
            if (!userChanged && !systemChanged) return;
            NSUInteger userGeneration = user.rescanGeneration, systemGeneration = system.rescanGeneration;
            dispatch_async(dispatch_get_main_queue(), ^{
                os_unfair_lock_lock(&sTemplateLock);
                BOOL rescanUser = userChanged && userGeneration == sCachedUserRoot.rescanGeneration;
                BOOL rescanSystem = systemChanged && systemGeneration == sCachedSystemRoot.rescanGeneration;
                os_unfair_lock_unlock(&sTemplateLock);
                if (!rescanUser && !rescanSystem) return;
                // The watcher and appDidBecomeActive funnel into this full user/system
                // rescan on main. It sets doingRescan on both directory calls.
                Class motion = objc_lookUpClass("FFMotionEffect");
                Method method = SpliceKit_checkedMethod(motion, sRescanSelector, YES,
                    "v24@0:8" SPLICEKIT_OBJC_BOOL "16" SPLICEKIT_OBJC_BOOL "20");
                if (method) ((void (*)(Class, SEL, BOOL, BOOL))method_getImplementation(method))(
                    motion, sRescanSelector, rescanUser, rescanSystem);
            });
        }
    });
}

static double SpliceKit_templateTime(void) {
    return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6;
}

static void SpliceKit_scanTemplates(id self, SEL cmd, NSString *path, int location, BOOL rescan,
                                   id origCache, id newCache, id library, unsigned int options) {
    SpliceKitScanIMP original = (SpliceKitScanIMP)atomic_load(&sScanOriginal);
    double start = SpliceKit_templateTime();
    SpliceKitTemplateScanScope *previous = sTemplateScope;
    sTemplateScope = NULL;
    BOOL hooked = NO, cached = NO;
    __block NSUInteger templates = 0;
    SpliceKitTemplateScanScope scope = { .manager = sTemplateManager, .path = path };
    SpliceKitCachedRoot *watchedRoot = SpliceKit_watchedRoot(location, path);
    NSString *reason = nil;
    NSUInteger rescanGeneration = 0;
    if (watchedRoot) {
        os_unfair_lock_lock(&sTemplateLock);
        if (rescan) {
            ++watchedRoot->rescanGeneration;
            watchedRoot->index = nil;
            watchedRoot->path = nil;
        }
        rescanGeneration = watchedRoot->rescanGeneration;
        os_unfair_lock_unlock(&sTemplateLock);
    }
    @try {
        SpliceKitTemplatePrefetch *prefetch = rescan ? nil : SpliceKit_takePrefetch(path);
        if (!prefetch && watchedRoot && path) {
            prefetch = [SpliceKitTemplatePrefetch startAtPath:path cacheDirectory:sTemplateCacheDirectory allowCached:NO];
        }
        if (prefetch) {
            scope.index = [prefetch awaitWithReason:&reason cached:&cached];
        } else {
            reason = @"root has no native rescan";
            NSString *failure = nil;
            scope.index = [SpliceKitTemplateIndex buildAtPath:path reason:&failure];
            if (failure) reason = failure;
        }
        if (scope.index) {
            hooked = SpliceKit_beginFileManagerHooks();
            if (!hooked) reason = @"NSFileManager implementations changed";
        }
        if (hooked) {
            BOOL (^isBundle)(NSString *) = location == 1 || location == 4 ? SpliceKit_bundleExtensionFilter() : nil;
            scope.predicate = ^BOOL(NSString *extension) {
                // Other extensions return nil before registering anything.
                BOOL pass = SpliceKit_isMotionTemplateExtension(extension) || (isBundle && isBundle(extension));
                templates += pass;
                return pass;
            };
            sTemplateScope = &scope;
        }
        original(self, cmd, path, location, rescan, origCache, newCache, library, options);
        if (cached && hooked && watchedRoot) {
            os_unfair_lock_lock(&sTemplateLock);
            if (rescanGeneration == watchedRoot->rescanGeneration) {
                watchedRoot->index = scope.index;
                watchedRoot->path = path;
            }
            os_unfair_lock_unlock(&sTemplateLock);
        }
    } @finally {
        sTemplateScope = previous;
        if (hooked) SpliceKit_endFileManagerHooks();
        double elapsed = SpliceKit_templateTime() - start;
        if (hooked) {
            SpliceKit_log(@"[TemplateScan] %@: %@ (%@), %lu entries, %lu templates, %.1f ms", path,
                          cached ? @"cached" : @"walked", reason, (unsigned long)scope.index.entryCount,
                          (unsigned long)templates, elapsed);
        } else {
            SpliceKit_log(@"[TemplateScan] %@: original scan (%@), %.1f ms", path,
                          reason ?: @"index unavailable", elapsed);
        }
    }
}

static BOOL SpliceKit_auditedMotionImage(IMP implementation) {
    Dl_info info;
    if (!dladdr((const void *)implementation, &info)) return NO;
    const struct mach_header_64 *header = info.dli_fbase;
    if (header->magic != MH_MAGIC_64) return NO;
    const struct load_command *command = (const struct load_command *)(header + 1);
    for (uint32_t i = 0; i < header->ncmds; ++i) {
        if (command->cmd == LC_UUID) {
            const struct uuid_command *uuid = (const struct uuid_command *)command;
            return !memcmp(uuid->uuid, sMotionUUID, sizeof(sMotionUUID));
        }
        command = (const struct load_command *)((const char *)command + command->cmdsize);
    }
    return NO;
}

static BOOL SpliceKit_installMotionScanHook(Class motion) {
    SEL scan = sel_registerName("scanTemplatesInDirectory:locationType:doingRescan:origCache:newCache:consolidatedLibrary:scanOptions:");
    SEL one = sel_registerName("scanTemplateAtRelPath:folderPath:locationType:doingRescan:origCache:newCache:consolidatedLibrary:scanOptions:");
    SEL valid = sel_registerName("isValidBundleExtension:");
    SEL rescan = sel_registerName("rescanUserEffects:systemEffects:");
    Class motionBundle = objc_lookUpClass("PCMotionBundle");
    Method scanMethod = SpliceKit_checkedMethod(motion, scan, YES, "v60@0:8@16i24" SPLICEKIT_OBJC_BOOL "28@32@40@48I56");
    Method itemMethod = SpliceKit_checkedMethod(motion, one, YES, "@68@0:8@16@24i32" SPLICEKIT_OBJC_BOOL "36@40@48@56I64");
    Method validMethod = SpliceKit_checkedMethod(motionBundle, valid, YES, SPLICEKIT_OBJC_BOOL "24@0:8@16");
    Method rescanMethod = SpliceKit_checkedMethod(motion, rescan, YES, "v24@0:8" SPLICEKIT_OBJC_BOOL "16" SPLICEKIT_OBJC_BOOL "20");
    if (!scanMethod || !itemMethod || !validMethod || !rescanMethod) return NO;
    os_unfair_lock_lock(&sTemplateLock);
    if (!atomic_load(&sScanOriginal)) {
        IMP scanIMP = method_getImplementation(scanMethod);
        IMP itemIMP = method_getImplementation(itemMethod);
        if (!SpliceKit_auditedMotionImage(scanIMP) || !SpliceKit_auditedMotionImage(itemIMP)) {
            os_unfair_lock_unlock(&sTemplateLock);
            return NO;
        }
        sRescanSelector = rescan;
        sMotionBundleClass = motionBundle;
        sBundleExtensionSelector = valid;
        sBundleExtension = (SpliceKitBundleExtensionIMP)method_getImplementation(validMethod);
        sAttributeCaller = (void *)((uintptr_t)itemIMP + sAttributeReturnOffset);
        atomic_store(&sScanOriginal, scanIMP);
        method_setImplementation(scanMethod, (IMP)SpliceKit_scanTemplates);
    }
    os_unfair_lock_unlock(&sTemplateLock);
    return YES;
}

static void SpliceKit_registerTemplateBundle(id self, SEL cmd, NSBundle *bundle, NSString *path) {
    SpliceKitRegisterIMP original = (SpliceKitRegisterIMP)atomic_load(&sRegisterOriginal);
    if (![bundle.bundlePath isEqualToString:sMotionBundlePath]) {
        original(self, cmd, bundle, path);
        return;
    }
    @try {
        // Flexo asks for principalClass before registerEffects; do the same to load the code.
        Class motion = objc_lookUpClass("FFMotionEffect");
        if (!motion) {
            (void)bundle.principalClass;
            motion = objc_lookUpClass("FFMotionEffect");
        }
        if (!atomic_load(&sScanOriginal) && !SpliceKit_installMotionScanHook(motion)) {
            SpliceKit_log(@"[TemplateScan] Original registration: unsupported MotionEffect methods or image");
        }
    } @catch (NSException *exception) {
        SpliceKit_log(@"[TemplateScan] Original registration: %@", exception.reason);
    }
    @try {
        original(self, cmd, bundle, path);
    } @finally {
        os_unfair_lock_lock(&sTemplateLock);
        sPrefetch = nil;
        if (method_getImplementation(sRegisterMethod) == (IMP)SpliceKit_registerTemplateBundle) {
            method_setImplementation(sRegisterMethod, (IMP)original);
        }
        os_unfair_lock_unlock(&sTemplateLock);
    }
}

static void SpliceKit_installTemplateRegistrationHook(Class effect) {
    SEL sel = sel_registerName("_registerEffectsInBundle:atPath:");
    Method method = SpliceKit_checkedMethod(effect, sel, YES, "v32@0:8@16@24");
    os_unfair_lock_lock(&sTemplateLock);
    if (method && !atomic_load(&sRegisterOriginal)) {
        sRegisterMethod = method;
        atomic_store(&sRegisterOriginal, method_getImplementation(method));
        method_setImplementation(method, (IMP)SpliceKit_registerTemplateBundle);
    } else if (!method) {
        sPrefetch = nil;
    }
    os_unfair_lock_unlock(&sTemplateLock);
}

static void SpliceKit_templateImageAdded(const struct mach_header *header, intptr_t slide) {
    (void)slide;
    if (atomic_load(&sRegisterOriginal)) return;
    Dl_info info;
    if (!dladdr(header, &info) || !info.dli_fname) return;
    const char *basename = strrchr(info.dli_fname, '/');
    if (basename && !strcmp(basename + 1, "Flexo")) {
        SpliceKit_installTemplateRegistrationHook(objc_lookUpClass("FFEffect"));
    }
}

__attribute__((visibility("hidden"))) void SpliceKit_installTemplateScanHooks(void) {
    NSBundle *main = NSBundle.mainBundle;
    NSString *identifier = main.bundleIdentifier;
    if (!([identifier isEqualToString:@"com.apple.FinalCut"] ||
          [identifier isEqualToString:@"com.apple.FinalCutApp"])) return;
    if (![main.infoDictionary[@"CFBundleShortVersionString"] isEqualToString:@"13.0.1"]) return;
    if (!SpliceKit_prepareFileManagerHooks()) return;
    NSString *bundlePath = [main.builtInPlugInsPath stringByAppendingPathComponent:@"MediaProviders/MotionEffect.fxp"];
    NSBundle *motion = bundlePath ? [NSBundle bundleWithPath:bundlePath] : nil;
    if (![motion.bundleIdentifier isEqualToString:@"com.apple.Motion.effect"]) return;
    sMotionBundlePath = motion.bundlePath;
    sTemplateCacheDirectory = SpliceKit_templateCacheDirectory();
    NSMutableDictionary *prefetch = [NSMutableDictionary dictionary];
    NSString *movies = [sTemplateManager URLForDirectory:NSMoviesDirectory inDomain:NSUserDomainMask
                                        appropriateForURL:nil create:NO error:NULL].path;
    if (movies) {
        sUserTemplatesPath = [movies stringByAppendingPathComponent:@"Motion Templates.localized"];
        prefetch[sUserTemplatesPath] = [SpliceKitTemplatePrefetch startAtPath:sUserTemplatesPath
                                                              cacheDirectory:sTemplateCacheDirectory allowCached:YES];
    }
    prefetch[sSystemTemplatesPath] = [SpliceKitTemplatePrefetch startAtPath:sSystemTemplatesPath
                                                            cacheDirectory:sTemplateCacheDirectory allowCached:YES];
    for (NSString *resource in @[@"PETemplates.localized", @"Templates.localized", @"iOSTemplates.localized",
                                 @"METemplates.localized", @"CETemplates.localized"]) {
        NSString *path = [motion pathForResource:resource ofType:nil];
        if (path) prefetch[path] = [SpliceKitTemplatePrefetch startAtPath:path cacheDirectory:nil allowCached:NO];
    }
    sPrefetch = prefetch;
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidFinishLaunchingNotification
        object:nil queue:nil usingBlock:^(__unused NSNotification *notification) { SpliceKit_recheckCachedRoots(); }];
    Class effect = objc_lookUpClass("FFEffect");
    if (effect) SpliceKit_installTemplateRegistrationHook(effect);
    else _dyld_register_func_for_add_image(SpliceKit_templateImageAdded);
}
