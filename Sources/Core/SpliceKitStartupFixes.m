//
//  SpliceKitStartupFixes.m
//  Applies startup and shutdown fixes for CloudContent and related FCP features.
//

#import "SpliceKitInternal.h"
#import <dlfcn.h>

#pragma mark - Crash Prevention & Startup Fixes
//
// FCP has a few code paths that crash or hang when running outside its normal
// signed/entitled environment. We patch them out before they have a chance to fire.
//
// These swizzles are applied in the constructor (before main), so they need to
// target classes that are available early — mostly Swift classes in the main
// binary and ProCore framework classes.
//

// Replacement IMPs for blocking problematic methods
static void noopMethod(id self, SEL _cmd) {
    SpliceKit_log(@"BLOCKED: -[%@ %@]", NSStringFromClass([self class]), NSStringFromSelector(_cmd));
}

static void noopMethodWithArg(id self, SEL _cmd, id arg) {
    SpliceKit_log(@"BLOCKED: -[%@ %@]", NSStringFromClass([self class]), NSStringFromSelector(_cmd));
}

static void noopCloudContentFirstLaunchWithCompletion(id self, SEL _cmd, id completion) {
    SpliceKit_log(@"BLOCKED CloudContent first launch: -[%@ %@]",
                  NSStringFromClass([self class]), NSStringFromSelector(_cmd));
    if (!completion) return;

    @try {
        void (^completionBlock)(NSError *) = completion;
        completionBlock(nil);
    } @catch (NSException *e) {
        SpliceKit_log(@"CloudContent first-launch completion callback failed: %@ %@", e.name, e.reason);
    }
}

static BOOL returnNO(id self, SEL _cmd) {
    SpliceKit_log(@"BLOCKED (returning NO): +[%@ %@]",
                  NSStringFromClass(object_getClass(self)), NSStringFromSelector(_cmd));
    return NO;
}

// Silent variant — no logging. Used for high-frequency swizzles like isSPVEnabled
// which gets called dozens of times during startup.
BOOL returnNO_silent(id self, SEL _cmd) {
    return NO;
}

static BOOL skipDefaultsMigration(id self, SEL _cmd, id source, id target) {
    return NO;
}

@interface SpliceKitSyntheticAXReferences : NSObject
@property (nonatomic, weak) id parent;
@property (nonatomic, weak) id delegate;
@property (nonatomic) BOOL hadParent;
@property (nonatomic) BOOL hasDelegate;
@end

@implementation SpliceKitSyntheticAXReferences
@end

typedef id (*SKSyntheticAXInit)(id __attribute__((ns_consumed)), SEL, id, id, void *, id, NSUInteger)
    __attribute__((ns_returns_retained));
static SKSyntheticAXInit sSyntheticAXInit;
static void (*sSyntheticAXSetDelegate)(id, SEL, id);
static id (*sSyntheticAXAttributeNames)(id, SEL);
static id (*sSyntheticAXAttributeValue)(id, SEL, id);
static char sSyntheticAXReferencesKey;
static __thread const void *sSyntheticAXValueElement;

static __attribute__((ns_returns_retained)) id
SKSyntheticAXInitHook(id self __attribute__((ns_consumed)), SEL cmd, id role, id parent,
                      void *contextInfo, id contextObject, NSUInteger index) {
    id element = sSyntheticAXInit(self, cmd, role, parent, contextInfo, contextObject, index);
    if (element) {
        SpliceKitSyntheticAXReferences *refs = [SpliceKitSyntheticAXReferences new];
        refs.parent = parent;
        refs.delegate = parent;
        refs.hadParent = (parent != nil);
        refs.hasDelegate = (parent != nil);
        objc_setAssociatedObject(element, &sSyntheticAXReferencesKey, refs, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return element;
}

static void SKSyntheticAXSetDelegateHook(id self, SEL cmd, id delegate) {
    @synchronized (self) {
        SpliceKitSyntheticAXReferences *refs = objc_getAssociatedObject(self, &sSyntheticAXReferencesKey);
        refs.delegate = delegate;
        refs.hasDelegate = (delegate != nil);
        sSyntheticAXSetDelegate(self, cmd, delegate);
    }
}

static id SKSyntheticAXAttributeNamesHook(id self, SEL cmd) {
    // The original value getter consults this list just to assert that a
    // listed attribute returned no value. FCP's assertion can signal SIGABRT.
    if (sSyntheticAXValueElement == (__bridge const void *)self) return @[];
    @synchronized (self) {
        SpliceKitSyntheticAXReferences *refs = objc_getAssociatedObject(self, &sSyntheticAXReferencesKey);
        __attribute__((objc_precise_lifetime)) id parent = refs.parent;
        __attribute__((objc_precise_lifetime)) id delegate = refs.delegate;
        if (!refs || (refs.hadParent && !parent) || (refs.hasDelegate && !delegate)) return @[];
        return sSyntheticAXAttributeNames(self, cmd);
    }
}

static id SKSyntheticAXAttributeValueHook(id self, SEL cmd, id attribute) {
    @synchronized (self) {
        SpliceKitSyntheticAXReferences *refs = objc_getAssociatedObject(self, &sSyntheticAXReferencesKey);
        __attribute__((objc_precise_lifetime)) id parent = refs.parent;
        __attribute__((objc_precise_lifetime)) id delegate = refs.delegate;
        if (!refs || (refs.hadParent && !parent) || (refs.hasDelegate && !delegate)) return nil;

        const void *previous = sSyntheticAXValueElement;
        sSyntheticAXValueElement = (__bridge const void *)self;
        @try {
            return sSyntheticAXAttributeValue(self, cmd, attribute);
        } @catch (NSException *exception) {
            SpliceKit_log(@"[Accessibility] Synthetic attribute lookup failed: %@", exception.reason);
            return nil;
        } @finally {
            sSyntheticAXValueElement = previous;
        }
    }
}

static void SpliceKit_fixSyntheticAccessibility(void) {
    if (sSyntheticAXInit) return;
    Class cls = objc_getClass("LKSyntheticUIElement");
    if (!cls || class_getInstanceSize(cls) != 64) return;
    const char *image = class_getImageName(cls);
    Dl_info classInfo;
    if (!image || !strstr(image, "/LunaKit.framework/") ||
        !dladdr((__bridge const void *)cls, &classInfo)) return;

    Ivar parent = class_getInstanceVariable(cls, "_parent");
    Ivar delegate = class_getInstanceVariable(cls, "_delegate");
    if (!parent || !delegate || ivar_getOffset(parent) != 48 || ivar_getOffset(delegate) != 56 ||
        strcmp(ivar_getTypeEncoding(parent), "@") || strcmp(ivar_getTypeEncoding(delegate), "@")) return;

    struct {
        SEL selector;
        const char *encoding;
        IMP replacement;
        Method method;
    } hooks[] = {
        {@selector(_initWithRole:parent:contextInfo:contextObject:contextIndex:), "@56@0:8@16@24^v32@40Q48", (IMP)SKSyntheticAXInitHook},
        {@selector(setDelegate:), "v24@0:8@16", (IMP)SKSyntheticAXSetDelegateHook},
        {@selector(accessibilityAttributeNames), "@16@0:8", (IMP)SKSyntheticAXAttributeNamesHook},
        {@selector(accessibilityAttributeValue:), "@24@0:8@16", (IMP)SKSyntheticAXAttributeValueHook},
    };
    Class superclass = class_getSuperclass(cls);
    for (NSUInteger i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++) {
        SEL selector = hooks[i].selector;
        Method method = class_getInstanceMethod(cls, selector);
        Dl_info implementation;
        if (!method || method == class_getInstanceMethod(superclass, selector) ||
            strcmp(method_getTypeEncoding(method), hooks[i].encoding) ||
            !dladdr((void *)method_getImplementation(method), &implementation) ||
            implementation.dli_fbase != classInfo.dli_fbase) return;
        hooks[i].method = method;
    }

    sSyntheticAXInit = (SKSyntheticAXInit)method_getImplementation(hooks[0].method);
    sSyntheticAXSetDelegate = (void (*)(id, SEL, id))method_getImplementation(hooks[1].method);
    sSyntheticAXAttributeNames = (id (*)(id, SEL))method_getImplementation(hooks[2].method);
    sSyntheticAXAttributeValue = (id (*)(id, SEL, id))method_getImplementation(hooks[3].method);
    for (NSUInteger i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++) {
        method_setImplementation(hooks[i].method, hooks[i].replacement);
    }
}

// PCUserDefaultsMigrator runs on quit and calls copyDataFromSource:toTarget:,
// which walks a potentially massive media directory tree via getattrlistbulk.
// On large libraries this hangs for 30+ seconds, making FCP feel like it froze.
// Since we don't need the migration, we just no-op it.
void SpliceKit_fixShutdownHang(void) {
    SpliceKit_fixSyntheticAccessibility();
    Class migrator = objc_getClass("PCUserDefaultsMigrator");
    if (migrator) {
        SEL sel = NSSelectorFromString(@"copyDataFromSource:toTarget:");
        Method m = class_getInstanceMethod(migrator, sel);
        const char *encoding = m ? method_getTypeEncoding(m) : NULL;
        if (encoding && encoding[0] == @encode(BOOL)[0] && strcmp(encoding + 1, "32@0:8@16@24") == 0) {
            method_setImplementation(m, (IMP)skipDefaultsMigration);
            SpliceKit_log(@"Swizzled PCUserDefaultsMigrator.copyDataFromSource: (fixes shutdown hang)");
        }
    }
}

static BOOL SpliceKit_replaceInstanceMethod(Class cls,
                                            SEL sel,
                                            IMP imp,
                                            const char *phase,
                                            NSString *trackingKey) {
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return NO;

    method_setImplementation(method, imp);
    SpliceKit_log(@"  [%s] Swizzled %s -%@", phase, class_getName(cls), NSStringFromSelector(sel));
    if (trackingKey.length > 0) {
        SpliceKit_trackSwizzle(trackingKey, YES);
    }
    return YES;
}

static BOOL SpliceKit_replaceClassMethod(Class cls,
                                         SEL sel,
                                         IMP imp,
                                         const char *phase,
                                         NSString *trackingKey) {
    Method method = class_getClassMethod(cls, sel);
    if (!method) return NO;

    method_setImplementation(method, imp);
    SpliceKit_log(@"  [%s] Swizzled %s +%@", phase, class_getName(cls), NSStringFromSelector(sel));
    if (trackingKey.length > 0) {
        SpliceKit_trackSwizzle(trackingKey, YES);
    }
    return YES;
}

static void SpliceKit_logCloudContentMethods(Class cls) {
    unsigned int methodCount = 0;
    Method *methods = class_copyMethodList(cls, &methodCount);
    for (unsigned int j = 0; j < methodCount && j < 30; j++) {
        SpliceKit_log(@"    method: %@", NSStringFromSelector(method_getName(methods[j])));
    }
    if (methods) free(methods);
}

static void SpliceKit_swizzleCloudContentClass(Class cls, const char *phase) {
    if (!cls) return;

    const char *name = class_getName(cls);
    if (!name) return;

    if (strstr(name, "CCFirstLaunchHelper") || strstr(name, "CloudContentFirstLaunchHelper")) {
        SpliceKit_log(@"  [%s] Found class: %s", phase, name);

        BOOL handled = NO;
        SEL asyncCompletionSel = NSSelectorFromString(@"setupAndPresentFirstLaunchIfNeededWithCompletionHandler:");
        handled |= SpliceKit_replaceInstanceMethod(cls,
                                                   asyncCompletionSel,
                                                   (IMP)noopCloudContentFirstLaunchWithCompletion,
                                                   phase,
                                                   @"CloudContentFirstLaunchHelper.setupAndPresent(completion:)");

        SEL directSel = NSSelectorFromString(@"setupAndPresentFirstLaunchIfNeeded");
        handled |= SpliceKit_replaceInstanceMethod(cls,
                                                   directSel,
                                                   (IMP)noopMethod,
                                                   phase,
                                                   @"CloudContentFirstLaunchHelper.setupAndPresent");

        if (!handled) {
            SpliceKit_log(@"  [%s] WARNING: %s exists but first-launch selectors were not found", phase, name);
            SpliceKit_logCloudContentMethods(cls);
            SpliceKit_trackSwizzle(@"CloudContentFirstLaunchHelper.setupAndPresent", NO);
            SpliceKit_trackSwizzle(@"CloudContentFirstLaunchHelper.setupAndPresent(completion:)", NO);
        }
    }

    if (strstr(name, "CloudContentCatalog") && !strstr(name, "RegistryManifest")) {
        SpliceKit_log(@"  [%s] Found class: %s", phase, name);

        SpliceKit_replaceInstanceMethod(cls,
                                        NSSelectorFromString(@"isCloudContentEnabled"),
                                        (IMP)returnNO_silent,
                                        phase,
                                        @"CloudContentCatalog.isCloudContentEnabled");
        SpliceKit_replaceInstanceMethod(cls,
                                        NSSelectorFromString(@"isRunningSubscriptionApp"),
                                        (IMP)returnNO_silent,
                                        phase,
                                        @"CloudContentCatalog.isRunningSubscriptionApp");
        SpliceKit_replaceInstanceMethod(cls,
                                        NSSelectorFromString(@"startListeningForApplicationDidBecomeActiveNotifications"),
                                        (IMP)noopMethod,
                                        phase,
                                        @"CloudContentCatalog.activeListener");

        SEL updateSel = NSSelectorFromString(@"updateCatalogAndRegistry");
        Method updateMethod = class_getInstanceMethod(cls, updateSel);
        if (updateMethod) {
            method_setImplementation(updateMethod, (IMP)noopMethod);
            SpliceKit_log(@"  [%s] Swizzled %s -updateCatalogAndRegistry", phase, name);
            SpliceKit_trackSwizzle(@"CloudContentCatalog.updateCatalogAndRegistry", YES);
        } else {
            SpliceKit_log(@"  [%s] NOTE: %s has no ObjC -updateCatalogAndRegistry selector; guarded related ObjC entry points instead", phase, name);
            SpliceKit_trackSwizzle(@"CloudContentCatalog.updateCatalogAndRegistry", NO);
        }
    }

    // CloudContentFeatureFlag — prevent user-visible first-launch UI paths.
    if (strstr(name, "CloudContentFeatureFlag")) {
        SpliceKit_log(@"  [%s] Found class: %s", phase, name);
        BOOL handled = NO;
        handled |= SpliceKit_replaceClassMethod(cls,
                                                @selector(isEnabled),
                                                (IMP)returnNO,
                                                phase,
                                                @"CloudContentFeatureFlag.isEnabled");
        handled |= SpliceKit_replaceClassMethod(cls,
                                                NSSelectorFromString(@"shouldShowFirstLaunchExperience"),
                                                (IMP)returnNO_silent,
                                                phase,
                                                @"CloudContentFeatureFlag.shouldShowFirstLaunchExperience");
        if (!handled) {
            SpliceKit_log(@"  [%s] WARNING: %s exists but known feature-flag selectors were not found", phase, name);
            SpliceKit_trackSwizzle(@"CloudContentFeatureFlag.isEnabled", NO);
        }
    }
}

static void SpliceKit_swizzleKnownCloudContentClasses(const char *phase) {
    const char *classNames[] = {
        "CCFirstLaunchHelper",
        "_TtC13Final_Cut_Pro29CloudContentFirstLaunchHelper",
        "_TtC17Final_Cut_Pro_App29CloudContentFirstLaunchHelper",
        "_TtC13Final_Cut_Pro19CloudContentCatalog",
        "_TtC17Final_Cut_Pro_App19CloudContentCatalog",
        "_TtC13Final_Cut_Pro23CloudContentFeatureFlag",
        "_TtC17Final_Cut_Pro_App23CloudContentFeatureFlag",
        NULL
    };

    for (int i = 0; classNames[i] != NULL; i++) {
        SpliceKit_swizzleCloudContentClass(objc_getClass(classNames[i]), phase);
    }
}

// Brute-force CloudContent neutralizer: first targets the known Swift/ObjC
// classes by exact runtime name, then enumerates registered classes to catch
// Apple renames between FCP editions and point releases.
void SpliceKit_swizzleCloudContentClasses(const char *phase) {
    SpliceKit_swizzleKnownCloudContentClasses(phase);

    int numClasses = objc_getClassList(NULL, 0);
    if (numClasses <= 0) return;

    Class *classes = (Class *)malloc(sizeof(Class) * numClasses);
    if (!classes) return;
    objc_getClassList(classes, numClasses);

    for (int i = 0; i < numClasses; i++) {
        const char *name = class_getName(classes[i]);
        if (!name) continue;
        if (strstr(name, "CCFirstLaunchHelper") ||
            strstr(name, "CloudContentFirstLaunchHelper") ||
            strstr(name, "CloudContentCatalog") ||
            strstr(name, "CloudContentFeatureFlag")) {
            SpliceKit_swizzleCloudContentClass(classes[i], phase);
        }
    }

    free(classes);
}

// CloudContent/ImagePlayground crashes at launch because:
//   PEAppController.presentMainWindowOnAppLaunch: checks CloudContentFeatureFlag.isEnabled,
//   which triggers CloudContentCatalog.shared -> CCFirstLaunchHelper -> CloudKit.
//   Without proper iCloud entitlements, CloudKit throws an uncaught exception.
//
// Fix: make the feature flag return NO so the entire code path is skipped.
// Same deal with FFImagePlayground.isAvailable — it goes through a similar CloudKit path.
void SpliceKit_disableCloudContent(void) {
    SpliceKit_log(@"Disabling CloudContent/ImagePlayground...");

    // Swift class names get mangled. Try the mangled name first, then the demangled form.
    Class ccFlag = objc_getClass("_TtC13Final_Cut_Pro23CloudContentFeatureFlag");
    if (!ccFlag) {
        ccFlag = objc_getClass("Final_Cut_Pro.CloudContentFeatureFlag");
    }

    if (ccFlag) {
        Method m = class_getClassMethod(ccFlag, @selector(isEnabled));
        if (m) {
            method_setImplementation(m, (IMP)returnNO);
            SpliceKit_log(@"  Swizzled +[CloudContentFeatureFlag isEnabled] -> NO");
            SpliceKit_trackSwizzle(@"CloudContentFeatureFlag.isEnabled", YES);
        } else {
            SpliceKit_log(@"  WARNING: +isEnabled not found on CloudContentFeatureFlag");
            SpliceKit_trackSwizzle(@"CloudContentFeatureFlag.isEnabled", NO);
        }
    } else {
        SpliceKit_log(@"  WARNING: CloudContentFeatureFlag class not found");
        SpliceKit_trackSwizzle(@"CloudContentFeatureFlag.isEnabled", NO);
    }

    Class ipClass = objc_getClass("_TtC5Flexo17FFImagePlayground");
    if (!ipClass) ipClass = objc_getClass("Flexo.FFImagePlayground");
    if (ipClass) {
        Method m = class_getClassMethod(ipClass, @selector(isAvailable));
        if (m) {
            method_setImplementation(m, (IMP)returnNO);
            SpliceKit_log(@"  Swizzled +[FFImagePlayground isAvailable] -> NO");
        }
    }

    // Handle the first-launch helper directly — the feature flag swizzle may not
    // take effect on all FCP versions, so we also noop the helper that triggers
    // CloudKit (which requires iCloud entitlements lost after re-signing).
    //
    // FCP < 12.2: ObjC class CCFirstLaunchHelper, method -setupAndPresentFirstLaunchIfNeededWithCompletionHandler:
    // FCP >= 12.2: Swift class CloudContentFirstLaunchHelper, method -setupAndPresentFirstLaunchIfNeeded
    Class ccHelper = objc_getClass("CCFirstLaunchHelper");
    if (ccHelper) {
        SEL sel = NSSelectorFromString(@"setupAndPresentFirstLaunchIfNeededWithCompletionHandler:");
        Method m = class_getInstanceMethod(ccHelper, sel);
        if (m) {
            method_setImplementation(m, (IMP)noopMethodWithArg);
            SpliceKit_log(@"  Handled CCFirstLaunchHelper (CloudKit entitlements fix)");
            SpliceKit_trackSwizzle(@"CloudContentFirstLaunchHelper.setupAndPresent(completion:)", YES);
        } else {
            SpliceKit_trackSwizzle(@"CloudContentFirstLaunchHelper.setupAndPresent(completion:)", NO);
        }
    }

    // Brute-force scan: enumerate ALL registered ObjC classes and swizzle anything
    // with CloudContent in the name. This avoids guessing Swift mangled names, which
    // vary by FCP version and compiler. At constructor time Swift classes may not be
    // registered yet (lazy loading), so we also retry this in WillFinishLaunching.
    SpliceKit_swizzleCloudContentClasses("constructor");
    SpliceKit_fixSyntheticAccessibility();

    SpliceKit_log(@"CloudContent/ImagePlayground disabled.");
}
