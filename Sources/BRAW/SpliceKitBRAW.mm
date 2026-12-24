//
//  SpliceKitBRAW.mm
//  Bootstraps BRAW integrations at launch and registers provider shims.
//

#import "SpliceKitBRAWInternal.h"

static NSString *SpliceKitBRAWLogFilePath(void) {
    return @"/tmp/splicekit-braw.log";
}

void SpliceKitBRAWTrace(NSString *message) {
    if (message.length == 0) return;

    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], message];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;

    NSString *path = SpliceKitBRAWLogFilePath();
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
    }

    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) return;

    @try {
        [handle seekToEndOfFile];
        [handle writeData:data];
    } @catch (__unused NSException *exception) {
    } @finally {
        [handle closeFile];
    }
}

NSArray *SpliceKitBRAWArrayFromContainer(id value) {
    if (!value || value == (id)kCFNull) return @[];
    if ([value isKindOfClass:[NSArray class]]) return value;

    SEL allObjectsSel = NSSelectorFromString(@"allObjects");
    if ([value respondsToSelector:allObjectsSel]) {
        id allObjects = ((id (*)(id, SEL))objc_msgSend)(value, allObjectsSel);
        if ([allObjects isKindOfClass:[NSArray class]]) return allObjects;
    }

    SEL countSel = @selector(count);
    SEL objectAtIndexSel = @selector(objectAtIndex:);
    if ([value respondsToSelector:countSel] && [value respondsToSelector:objectAtIndexSel]) {
        NSUInteger count = ((NSUInteger (*)(id, SEL))objc_msgSend)(value, countSel);
        NSMutableArray *items = [NSMutableArray arrayWithCapacity:count];
        for (NSUInteger i = 0; i < count; i++) {
            id item = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(value, objectAtIndexSel, i);
            if (item) [items addObject:item];
        }
        return items;
    }

    return @[];
}

static NSString *const kSpliceKitBRAWUTI = @"com.blackmagic-design.braw-movie";
static NSString *const kSpliceKitBRAW2UTI = @"com.blackmagic-design.braw2-movie";
static const FourCharCode kSpliceKitBRAWCodecType = 'braw';

static NSArray<NSString *> *SpliceKitBRAWUniqueStrings(NSArray *base, NSArray<NSString *> *extras) {
    NSMutableOrderedSet<NSString *> *values = [NSMutableOrderedSet orderedSet];
    for (id item in SpliceKitBRAWArrayFromContainer(base)) {
        if ([item isKindOfClass:[NSString class]] && ((NSString *)item).length) {
            [values addObject:item];
        }
    }
    for (NSString *item in extras) {
        if (item.length) {
            [values addObject:item];
        }
    }
    return values.array ?: @[];
}

static IMP sSpliceKitBRAWOriginalProviderFigExtensionsIMP = NULL;
static IMP sSpliceKitBRAWOriginalProviderFigUTIsIMP = NULL;

BOOL SpliceKitBRAWBoolDefault(NSString *key, BOOL fallback) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:key] == nil) {
        return fallback;
    }
    return [defaults boolForKey:key];
}

static id SpliceKitBRAWProviderFigExtensions(id self, SEL _cmd) {
    id base = sSpliceKitBRAWOriginalProviderFigExtensionsIMP
        ? ((id (*)(id, SEL))sSpliceKitBRAWOriginalProviderFigExtensionsIMP)(self, _cmd)
        : nil;
    return [SpliceKitBRAWUniqueStrings(base, @[@"braw"]) copy];
}

static id SpliceKitBRAWProviderFigUTIs(id self, SEL _cmd) {
    id base = sSpliceKitBRAWOriginalProviderFigUTIsIMP
        ? ((id (*)(id, SEL))sSpliceKitBRAWOriginalProviderFigUTIsIMP)(self, _cmd)
        : nil;
    // Advertise both BRAW UTIs so the provider-level recognition matches what
    // the UTType conformance hook (at line ~633) already claims. Without braw2
    // here, clips authored on newer Blackmagic cameras can hit the provider
    // lookup as "unknown" even though downstream UTType checks accept them.
    return [SpliceKitBRAWUniqueStrings(base, @[kSpliceKitBRAWUTI, kSpliceKitBRAW2UTI]) copy];
}

BOOL SpliceKitBRAWRegisterProviderShimPhase(NSString *phase, NSMutableDictionary *details) {
    if ([phase isEqualToString:@"noop"]) {
        details[@"phase"] = @"noop";
        return YES;
    }

    Class providerFigClass = objc_getClass("FFProviderFig");
    details[@"phase"] = phase ?: @"both";
    details[@"providerFigClass"] = providerFigClass ? NSStringFromClass(providerFigClass) : (id)[NSNull null];
    if (!providerFigClass) {
        return NO;
    }

    if ([phase isEqualToString:@"lookup"]) {
        return YES;
    }

    @try {
        Method extensionsMethod = class_getClassMethod(providerFigClass, @selector(extensions));
        Method utisMethod = class_getClassMethod(providerFigClass, @selector(utis));
        details[@"hasExtensionsMethod"] = @(extensionsMethod != NULL);
        details[@"hasUTIsMethod"] = @(utisMethod != NULL);

        if ([phase isEqualToString:@"methods"]) {
            return extensionsMethod && utisMethod;
        }

        if (!extensionsMethod || !utisMethod) {
            return NO;
        }

        BOOL shouldSwizzleExtensions = [phase isEqualToString:@"extensions"] || [phase isEqualToString:@"both"];
        BOOL shouldSwizzleUTIs = [phase isEqualToString:@"utis"] || [phase isEqualToString:@"both"];

        if (shouldSwizzleExtensions && !sSpliceKitBRAWOriginalProviderFigExtensionsIMP) {
            sSpliceKitBRAWOriginalProviderFigExtensionsIMP = method_getImplementation(extensionsMethod);
            method_setImplementation(extensionsMethod, (IMP)SpliceKitBRAWProviderFigExtensions);
        }
        if (shouldSwizzleUTIs && !sSpliceKitBRAWOriginalProviderFigUTIsIMP) {
            sSpliceKitBRAWOriginalProviderFigUTIsIMP = method_getImplementation(utisMethod);
            method_setImplementation(utisMethod, (IMP)SpliceKitBRAWProviderFigUTIs);
        }

        details[@"extensionsSwizzled"] = @(sSpliceKitBRAWOriginalProviderFigExtensionsIMP != NULL);
        details[@"utisSwizzled"] = @(sSpliceKitBRAWOriginalProviderFigUTIsIMP != NULL);
        return YES;
    } @catch (NSException *exception) {
        details[@"exceptionName"] = exception.name ?: @"";
        details[@"exceptionReason"] = exception.reason ?: @"";
        return NO;
    }
}

#if SPLICEKIT_HAS_BRAW_SDK

SPLICEKIT_BRAW_EXTERN_C void SpliceKit_installBRAWProviderShim(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableDictionary *details = [NSMutableDictionary dictionary];
        (void)SpliceKitBRAWRegisterProviderShimPhase(@"both", details);
    });
}

#endif

// Declared in SpliceKitBRAWDecoderInProcess.mm (same dylib — direct link).
// Registers a VT video decoder for every BRAW FourCC via VTRegisterVideoDecoder,
// so .braw decode dispatches into our process without any plugin bundle on disk.
// Idempotent (dispatch_once-guarded internally).
extern "C" BOOL SpliceKitBRAW_registerInProcessDecoder(void);

SPLICEKIT_BRAW_EXTERN_C void SpliceKit_bootstrapBRAWAtLaunchPhase(NSString *phase) {
    NSString *phaseName = [phase isKindOfClass:[NSString class]] ? phase : @"unknown";

    // Gate the entire BRAW integration on the user having a valid Mac App
    // Store copy of Braw Toolbox installed. Without it, we register nothing:
    // no in-process decoder, no VT/UTI/AV hooks, no workflow plugins.
    if (!SpliceKit_isBRAWToolboxInstalled()) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[startup] phase=%@ skipped: Braw Toolbox not installed",
                                                      phaseName]);
        return;
    }

    // In-process decoder registration runs every time regardless of whether
    // the legacy MediaExtension bundles are present on disk. If a bundle IS
    // also present it will register its own VT decoder for the same FourCC;
    // VT dispatches to the most recent registration, and we run at dylib
    // bootstrap before the bundle directory sweep, so ours ends up ordered
    // correctly. We want the in-process path to become canonical and replace
    // the bundle path entirely over time.
    SpliceKitBRAW_registerInProcessDecoder();

    BOOL bundlesPresent =
        ([[NSFileManager defaultManager] fileExistsAtPath:SpliceKitBRAWBundlePath(@"FormatReaders/SpliceKitBRAWImport.bundle")] ||
         [[NSFileManager defaultManager] fileExistsAtPath:SpliceKitBRAWBundlePath(@"Codecs/SpliceKitBRAWDecoder.bundle")]);

    BOOL installProviderShim = SpliceKitBRAWBoolDefault(@"SpliceKitInstallBRAWProviderShimAtLaunch", bundlesPresent);
    BOOL registerWorkflowPlugins = SpliceKitBRAWBoolDefault(@"SpliceKitRegisterBRAWWorkflowPluginsAtLaunch", bundlesPresent);
    BOOL enableWillLaunch = SpliceKitBRAWBoolDefault(@"SpliceKitBootstrapBRAWAtWillLaunch", bundlesPresent);
    BOOL enableDidLaunch = SpliceKitBRAWBoolDefault(@"SpliceKitBootstrapBRAWAtDidLaunch", bundlesPresent);
    BOOL installUTIHook = SpliceKitBRAWBoolDefault(@"SpliceKitInstallBRAWUTIHookAtLaunch", bundlesPresent);
    BOOL installAVHook = SpliceKitBRAWBoolDefault(@"SpliceKitInstallBRAWAVURLAssetHookAtLaunch", bundlesPresent);

    BOOL phaseEnabled = [phaseName isEqualToString:@"will-launch"] ? enableWillLaunch : enableDidLaunch;
    SpliceKitBRAWTrace([NSString stringWithFormat:@"[startup] phase=%@ enabled=%@ bundlesPresent=%@ shim=%@ register=%@ utiHook=%@ avHook=%@",
                        phaseName,
                        phaseEnabled ? @"YES" : @"NO",
                        bundlesPresent ? @"YES" : @"NO",
                        installProviderShim ? @"YES" : @"NO",
                        registerWorkflowPlugins ? @"YES" : @"NO",
                        installUTIHook ? @"YES" : @"NO",
                        installAVHook ? @"YES" : @"NO"]);

    if (!phaseEnabled || !bundlesPresent) {
        return;
    }

    NSMutableDictionary *details = [NSMutableDictionary dictionary];
    details[@"phase"] = phaseName;

    // Install UTI / AV hooks first so they are in place before the workflow
    // plugin registration actually triggers any media-readable probe.
    if (installUTIHook) {
        BOOL utiInstalled = SpliceKit_installBRAWUTITypeConformanceHook();
        details[@"utiConformanceHookInstalled"] = @(utiInstalled);
    }

    if (installAVHook) {
        BOOL avInstalled = SpliceKit_installBRAWAVURLAssetMIMEHook();
        details[@"avURLAssetMIMEHookInstalled"] = @(avInstalled);
    }

    if (installProviderShim) {
        BOOL shimInstalled = SpliceKitBRAWRegisterProviderShimPhase(@"both", details);
        details[@"providerShimInstalled"] = @(shimInstalled);
    }

    if (registerWorkflowPlugins) {
        SpliceKitBRAWRegisterProfessionalWorkflowPlugins(details);
    }

    SpliceKitBRAWTrace([NSString stringWithFormat:@"[startup] phase=%@ diagnostics=%@",
                        phaseName,
                        details]);
}
