//
//  SpliceKitImportScanFxPlugs.m
//  Completes failed FxPlug registrations so they do not delay Motion.
//

#import "SpliceKitImportScanInternal.h"

static NSString * const kWaitForFailedFxPlugsKey = @"SpliceKitWaitForFailedFxPlugs";

#pragma mark - FxPlugs that fail to register
typedef void (^SpliceKitFxPlugRegistered)(BOOL success, NSError *error);

static char kFxPlugRegisteringKey;
static IMP sOrigLoadDeferredPlugins = NULL;
static IMP sOrigRegisterDynamicPlugIns = NULL;
static ptrdiff_t sFxPlugRegisteredOffset = 0;

static void SpliceKitImportScan_finishFailedFxPlug(id handler) {
    // While registering, a lost connection is reported too, but the plug-in
    // manager counts that plug-in itself once registration returns.
    if (!handler || objc_getAssociatedObject(handler, &kFxPlugRegisteringKey)) return;
    void (^finished)(void) = SpliceKit_sendMsg(handler, NSSelectorFromString(@"deferralCompletionBlock"));
    if (!finished) return;
    finished();

    // FxLoadPlugins::getNumberOfPluginsLeftToLoad(), a static function.
    long (*pluginsLeft)(void) =
        (long (*)(void))dlsym(RTLD_DEFAULT, "_ZN13FxLoadPlugins28getNumberOfPluginsLeftToLoadEv");
    NSBundle *bundle = SpliceKit_sendMsg(handler, NSSelectorFromString(@"getBundle"));
    SpliceKit_log(@"[ImportScan] FxPlug %@ failed to register; Motion no longer waits for it (%ld still loading)",
                  bundle.bundleIdentifier, pluginsLeft ? pluginsLeft() : -1L);
}

// Runs only for plug-ins whose loading was deferred, which are the ones Motion
// waits for.
static void SpliceKitImportScan_loadDeferredPlugins(id self, SEL _cmd) {
    CFTypeRef *slot = (CFTypeRef *)((uint8_t *)(__bridge void *)self + sFxPlugRegisteredOffset);
    if (*slot) {
        SpliceKitFxPlugRegistered original = (__bridge_transfer SpliceKitFxPlugRegistered)*slot;
        __weak id weakHandler = self;
        SpliceKitFxPlugRegistered wrapper = ^(BOOL success, NSError *error) {
            original(success, error);
            if (!success) SpliceKitImportScan_finishFailedFxPlug(weakHandler);
        };
        *slot = CFBridgingRetain([wrapper copy]);
    }
    ((void (*)(id, SEL))sOrigLoadDeferredPlugins)(self, _cmd);
}

static void SpliceKitImportScan_registerDynamicPlugIns(id self, SEL _cmd, id endpoint) {
    objc_setAssociatedObject(self, &kFxPlugRegisteringKey, @YES, OBJC_ASSOCIATION_RETAIN);
    ((void (*)(id, SEL, id))sOrigRegisterDynamicPlugIns)(self, _cmd, endpoint);
    objc_setAssociatedObject(self, &kFxPlugRegisteringKey, nil, OBJC_ASSOCIATION_RETAIN);
}

BOOL SpliceKitImportScan_installFailedFxPlugs(void) {
    if ([[NSUserDefaults standardUserDefaults] boolForKey:kWaitForFailedFxPlugsKey]) return NO;
    Class cls = objc_getClass("PROBundleHandler");
    SEL loadSelector = NSSelectorFromString(@"loadDeferredPlugins");
    SEL registerSelector = NSSelectorFromString(@"registerDynamicPlugInsAsynch:");
    Ivar registered = NULL;
    if (!cls ||
        !SpliceKitImportScan_findIvar(cls, "dynamicRegCompletionBlock", "@", &registered) ||
        !SpliceKitImportScan_hasMethod(cls, loadSelector, "v@:") ||
        !SpliceKitImportScan_hasMethod(cls, registerSelector, "v@:@") ||
        !SpliceKitImportScan_hasMethod(cls, NSSelectorFromString(@"deferralCompletionBlock"), "@?@:") ||
        !SpliceKitImportScan_hasMethod(cls, NSSelectorFromString(@"getBundle"), "@@:")) {
        SpliceKit_log(@"[ImportScan] PROBundleHandler layout not recognized; failed FxPlugs still delay Motion");
        return NO;
    }
    sFxPlugRegisteredOffset = ivar_getOffset(registered);
    // Registration first: without it a failure could be counted twice.
    return SpliceKitImportScan_hook(cls, registerSelector, (IMP)SpliceKitImportScan_registerDynamicPlugIns,
                                    &sOrigRegisterDynamicPlugIns,
                                    "-[PROBundleHandler registerDynamicPlugInsAsynch:]") &&
           SpliceKitImportScan_hook(cls, loadSelector, (IMP)SpliceKitImportScan_loadDeferredPlugins,
                                    &sOrigLoadDeferredPlugins, "-[PROBundleHandler loadDeferredPlugins]");
}
