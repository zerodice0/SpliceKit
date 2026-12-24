//
//  SpliceKitBRAWProbesProvider.mm
//  Reports Final Cut Pro provider and professional workflow diagnostics for BRAW media.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

static NSString *SpliceKitBRAWMissingReasonName(NSInteger reason) {
    switch (reason) {
        case 0: return @"none";
        case 2: return @"rosetta-required";
        case 3: return @"video-decoder-disabled";
        case 4: return @"video-decoder-conflict";
        case 5: return @"format-reader-disabled";
        case 6: return @"format-reader-conflict";
        case 7: return @"format-reader-unavailable";
        case 8: return @"stale-media-reader-cache";
        default: return [NSString stringWithFormat:@"unknown-%ld", (long)reason];
    }
}

static NSDictionary *SpliceKitBRAWProviderProbeForPath(NSString *path, BOOL includeProviderValidation) {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"path"] = path ?: @"";

    if (!path.length) {
        result[@"error"] = @"missing path";
        return result;
    }

    Class providerClass = objc_getClass("FFProvider");
    Class providerFigClass = objc_getClass("FFProviderFig");
    if (!providerClass || !providerFigClass) {
        result[@"error"] = @"FFProvider / FFProviderFig classes are unavailable";
        return result;
    }

    NSURL *url = [NSURL fileURLWithPath:path];
    NSString *extension = url.pathExtension ?: @"";
    NSString *uti = ((id (*)(id, SEL, id))objc_msgSend)(providerClass, NSSelectorFromString(@"getUTTypeForURL:"), url);

    result[@"extension"] = extension;
    result[@"uti"] = uti ?: (id)[NSNull null];
    result[@"providerShimClass"] = NSStringFromClass(providerFigClass) ?: (id)[NSNull null];
    result[@"providerFigExtensions"] = SpliceKitBRAWArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(providerFigClass, @selector(extensions))) ?: @[];
    result[@"providerFigUTIs"] = SpliceKitBRAWArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(providerFigClass, @selector(utis))) ?: @[];

    if (!includeProviderValidation) {
        return result;
    }

    Class resolvedClass = ((Class (*)(id, SEL, id, id))objc_msgSend)(
        providerClass,
        NSSelectorFromString(@"providerClassForUTIType:extension:"),
        uti,
        extension);
    if (resolvedClass) {
        result[@"providerClass"] = NSStringFromClass(resolvedClass);
    } else {
        result[@"providerClass"] = [NSNull null];
    }

    BOOL pluginMissing = NO;
    int missingReason = 0;
    BOOL validSource = ((BOOL (*)(id, SEL, id, BOOL *, int *))objc_msgSend)(
        providerClass,
        NSSelectorFromString(@"providerHasValidSourceForURL:pluginMissing:missingReason:"),
        url,
        &pluginMissing,
        &missingReason);
    result[@"providerHasValidSource"] = @(validSource);
    result[@"pluginMissing"] = @(pluginMissing);
    result[@"missingReason"] = @(missingReason);
    result[@"missingReasonName"] = SpliceKitBRAWMissingReasonName(missingReason);

    if (!validSource && pluginMissing && missingReason == 8 && providerFigClass) {
        ((void (*)(id, SEL, id))objc_msgSend)(
            providerFigClass,
            NSSelectorFromString(@"invalidateMediaReaderForURL:"),
            url);
        BOOL retryPluginMissing = NO;
        int retryReason = 0;
        BOOL retryValid = ((BOOL (*)(id, SEL, id, BOOL *, int *))objc_msgSend)(
            providerClass,
            NSSelectorFromString(@"providerHasValidSourceForURL:pluginMissing:missingReason:"),
            url,
            &retryPluginMissing,
            &retryReason);
        result[@"afterInvalidate"] = @{
            @"providerHasValidSource": @(retryValid),
            @"pluginMissing": @(retryPluginMissing),
            @"missingReason": @(retryReason),
            @"missingReasonName": SpliceKitBRAWMissingReasonName(retryReason),
        };
    }

    id provider = ((id (*)(id, SEL, id))objc_msgSend)(providerClass, NSSelectorFromString(@"newProviderForURL:"), url);
    if (provider) {
        result[@"newProviderClass"] = NSStringFromClass([provider class]) ?: (id)[NSNull null];

        int providerReason = 0;
        if ([provider respondsToSelector:NSSelectorFromString(@"pluginMissing:")]) {
            BOOL providerMissing = ((BOOL (*)(id, SEL, int *))objc_msgSend)(
                provider,
                NSSelectorFromString(@"pluginMissing:"),
                &providerReason);
            result[@"providerInstancePluginMissing"] = @(providerMissing);
            result[@"providerInstanceMissingReason"] = @(providerReason);
            result[@"providerInstanceMissingReasonName"] = SpliceKitBRAWMissingReasonName(providerReason);
        }

        if ([provider respondsToSelector:NSSelectorFromString(@"copyMediaExtensionInfo")]) {
            id info = ((id (*)(id, SEL))objc_msgSend)(provider, NSSelectorFromString(@"copyMediaExtensionInfo"));
            if (info) {
                result[@"mediaExtensionInfo"] = info;
            }
        }

        id source = ((id (*)(id, SEL))objc_msgSend)(provider, NSSelectorFromString(@"newFirstVideoSource"));
        if (!source) {
            id audioSource = ((id (*)(id, SEL))objc_msgSend)(provider, NSSelectorFromString(@"firstAudioSource"));
            if (audioSource) {
                source = audioSource;
            }
        }
        if (source) {
            result[@"sourceClass"] = NSStringFromClass([source class]) ?: (id)[NSNull null];
            if ([source respondsToSelector:@selector(isValid)]) {
                BOOL sourceValid = ((BOOL (*)(id, SEL))objc_msgSend)(source, @selector(isValid));
                result[@"sourceValid"] = @(sourceValid);
            }
        }
    }

    return result;
}

SPLICEKIT_BRAW_EXTERN_C NSDictionary *SpliceKit_handleBRAWProviderProbe(NSDictionary *params) {
    SpliceKitBRAWTrace([NSString stringWithFormat:@"[providerProbe] begin params=%@", params ?: @{}]);
    NSMutableArray<NSDictionary *> *skipped = [NSMutableArray array];
    NSArray<NSString *> *paths = SpliceKitBRAWResolveProbePaths(params, skipped);
    if (paths.count == 0) {
        SpliceKitBRAWTrace(@"[providerProbe] no paths resolved");
        return SpliceKitBRAWErrorResult(@"No .braw paths were resolved. Provide `path`/`handle`, or select a .braw clip in the active timeline.");
    }

    BOOL installProviderShim = [params[@"installProviderShim"] boolValue];
    BOOL registerWorkflowPlugins = [params[@"registerWorkflowPlugins"] boolValue];
    BOOL installUTIHook = [params[@"installUTIHook"] boolValue];
    BOOL installAVHook = [params[@"installAVHook"] boolValue];
    BOOL includeProviderValidation = [params[@"includeProviderValidation"] boolValue];
    NSString *installPhase = [params[@"installPhase"] isKindOfClass:[NSString class]] ? params[@"installPhase"] : @"both";
    BOOL installOnMainThread = [params[@"installOnMainThread"] boolValue];
    __block BOOL installResult = NO;
    NSMutableDictionary *installDiagnostics = [NSMutableDictionary dictionary];

    if (installUTIHook) {
        BOOL utiInstalled = SpliceKit_installBRAWUTITypeConformanceHook();
        installDiagnostics[@"utiConformanceHookInstalled"] = @(utiInstalled);
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[providerProbe] UTI hook install result=%@", utiInstalled ? @"YES" : @"NO"]);
    }
    if (installAVHook) {
        BOOL avInstalled = SpliceKit_installBRAWAVURLAssetMIMEHook();
        installDiagnostics[@"avURLAssetMIMEHookInstalled"] = @(avInstalled);
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[providerProbe] AV hook install result=%@", avInstalled ? @"YES" : @"NO"]);
    }
    if (installProviderShim) {
        if (installOnMainThread) {
            SpliceKitBRAWTrace(@"[providerProbe] install provider shim on main thread begin");
            SpliceKit_executeOnMainThread(^{
                installResult = SpliceKitBRAWRegisterProviderShimPhase(installPhase, installDiagnostics);
            });
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[providerProbe] install provider shim on main thread end result=%@", installResult ? @"YES" : @"NO"]);
        } else {
            SpliceKitBRAWTrace(@"[providerProbe] install provider shim begin");
            installResult = SpliceKitBRAWRegisterProviderShimPhase(installPhase, installDiagnostics);
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[providerProbe] install provider shim end result=%@", installResult ? @"YES" : @"NO"]);
        }
        if (![params[@"returnStateAfterInstall"] boolValue]) {
            SpliceKitBRAWTrace(@"[providerProbe] returning after install only");
            return @{
                @"status": @"ok",
                @"paths": paths,
                @"skipped": skipped,
                @"providerShimInstalled": @(installResult),
                @"registerWorkflowPlugins": @(registerWorkflowPlugins),
                @"installPhase": installPhase,
                @"installOnMainThread": @(installOnMainThread),
                @"installDiagnostics": installDiagnostics,
                @"includeProviderValidation": @(includeProviderValidation),
            };
        }
    }

    if (registerWorkflowPlugins) {
        SpliceKitBRAWTrace(@"[providerProbe] register workflow plugins begin");
        SpliceKitBRAWRegisterProfessionalWorkflowPlugins(installDiagnostics);
        SpliceKitBRAWTrace(@"[providerProbe] register workflow plugins end");
        ((void (*)(id, SEL, id))objc_msgSend)(
            objc_getClass("FFProviderFig"),
            NSSelectorFromString(@"invalidateMediaReaderForURL:"),
            [NSURL fileURLWithPath:paths.firstObject]);
        SpliceKitBRAWTrace(@"[providerProbe] invalidated media reader cache");
    }

    SpliceKitBRAWTrace(@"[providerProbe] validating provider state");
    NSMutableDictionary *result = [[SpliceKitBRAWProviderProbeForPath(paths.firstObject, includeProviderValidation) mutableCopy] ?: [NSMutableDictionary dictionary] mutableCopy];
    result[@"status"] = result[@"error"] ? @"error" : @"ok";
    result[@"paths"] = paths;
    result[@"skipped"] = skipped;
    result[@"providerShimInstalled"] = @(installProviderShim && installResult);
    result[@"registerWorkflowPlugins"] = @(registerWorkflowPlugins);
    result[@"installUTIHook"] = @(installUTIHook);
    result[@"installAVHook"] = @(installAVHook);
    result[@"installPhase"] = installPhase;
    result[@"installOnMainThread"] = @(installOnMainThread);
    result[@"installDiagnostics"] = installDiagnostics;
    result[@"includeProviderValidation"] = @(includeProviderValidation);
    SpliceKitBRAWTrace([NSString stringWithFormat:@"[providerProbe] end status=%@", result[@"status"] ?: @"<nil>"]);
    return result;
}

#endif
