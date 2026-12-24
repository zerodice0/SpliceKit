//
//  SpliceKitBRAW.mm
//  Registers BRAW workflow plugins and provider shims at launch. Supplies the entry points used when SDK headers are unavailable.
//

#import "SpliceKitBRAWInternal.h"

extern "C" void MTRegisterPluginFormatReaderBundleDirectory(CFURLRef directoryURL);
extern "C" void VTRegisterVideoDecoderBundleDirectory(CFURLRef directoryURL);

typedef int64_t (*SpliceKitBRAWPCRegisterMediaExtensionFormatReadersFn)(void);
typedef int64_t (*SpliceKitBRAWPCRegisterFormatReadersFromAppBundleFn)(bool);
typedef int64_t (*SpliceKitBRAWPCRegisterFormatReadersFromDirectoryFn)(CFURLRef, bool);
typedef int64_t (*SpliceKitBRAWPCRegisterVideoCodecsFromAppBundleFn)(CFDictionaryRef _Nullable *);
typedef int64_t (*SpliceKitBRAWPCRegisterVideoCodecsDirectoryFn)(CFURLRef, bool, CFDictionaryRef _Nullable *);
typedef int64_t (*SpliceKitBRAWPCRegisterVideoCodecBundleInProcessFn)(CFBundleRef, CFDictionaryRef _Nullable *);
typedef int64_t (*SpliceKitBRAWPCRegisterVideoCodecsFromPlugInsDirFn)(CFURLRef, CFDictionaryRef _Nullable *);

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

static NSString *SpliceKitBRAWBundlePath(NSString *subpath) {
    NSString *pluginsPath = [[NSBundle mainBundle] builtInPlugInsPath];
    if (pluginsPath.length == 0 || subpath.length == 0) return nil;
    return [pluginsPath stringByAppendingPathComponent:subpath];
}

static NSURL *SpliceKitBRAWDirectoryURL(NSString *subpath) {
    NSString *path = SpliceKitBRAWBundlePath(subpath);
    if (path.length == 0) return nil;
    return [NSURL fileURLWithPath:path isDirectory:YES];
}

static NSString *SpliceKitBRAWResolveProCorePath(void) {
    Class proCoreClass = objc_getClass("PCFeatureFlags");
    if (proCoreClass) {
        NSBundle *bundle = [NSBundle bundleForClass:proCoreClass];
        if (bundle.executablePath.length > 0) {
            return bundle.executablePath;
        }
    }

    NSString *privateFrameworksPath = [[NSBundle mainBundle] privateFrameworksPath];
    if (privateFrameworksPath.length > 0) {
        NSString *candidate = [privateFrameworksPath stringByAppendingPathComponent:@"ProCore.framework/Versions/A/ProCore"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
            return candidate;
        }
    }

    return @"/Applications/Final Cut Pro.app/Contents/Frameworks/ProCore.framework/Versions/A/ProCore";
}

static void *SpliceKitBRAWOpenProCoreHandle(NSMutableDictionary *details) {
    NSString *proCorePath = SpliceKitBRAWResolveProCorePath();
    details[@"proCorePath"] = proCorePath;
    void *handle = dlopen(proCorePath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL | RTLD_NOLOAD);
    details[@"proCoreUsedExistingImage"] = @(handle != NULL);
    if (!handle) {
        handle = dlopen(proCorePath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    }
    if (!handle) {
        NSString *error = @(dlerror() ?: "dlopen failed");
        details[@"proCoreOpenError"] = error;
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[register] ProCore dlopen failed %@", error]);
        return NULL;
    }
    details[@"proCoreOpened"] = @YES;
    return handle;
}

static BOOL SpliceKitBRAWLoadBundleAtPath(NSString *path, NSString *label, NSMutableDictionary *details) {
    NSString *existsKey = [NSString stringWithFormat:@"%@BundleExists", label];
    NSString *loadedKey = [NSString stringWithFormat:@"%@BundleLoaded", label];
    NSString *pathKey = [NSString stringWithFormat:@"%@BundlePath", label];
    NSString *errorKey = [NSString stringWithFormat:@"%@BundleError", label];
    NSString *identifierKey = [NSString stringWithFormat:@"%@BundleIdentifier", label];

    details[pathKey] = path ?: (id)[NSNull null];
    BOOL exists = path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:path];
    details[existsKey] = @(exists);
    SpliceKitBRAWTrace([NSString stringWithFormat:@"[%@] load start path=%@", label, path ?: @"<nil>"]);
    if (!exists) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[%@] load skipped missing bundle", label]);
        return NO;
    }

    NSBundle *bundle = [NSBundle bundleWithPath:path];
    if (!bundle) {
        details[loadedKey] = @NO;
        details[errorKey] = @"NSBundle bundleWithPath: returned nil";
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[%@] bundleWithPath returned nil", label]);
        return NO;
    }

    if (bundle.bundleIdentifier.length > 0) {
        details[identifierKey] = bundle.bundleIdentifier;
    }

    NSError *error = nil;
    BOOL loaded = bundle.loaded || [bundle loadAndReturnError:&error];
    details[loadedKey] = @(loaded);
    if (!loaded && error) {
        details[errorKey] = error.localizedDescription ?: @"load failed";
    }
    SpliceKitBRAWTrace([NSString stringWithFormat:@"[%@] load result=%@ error=%@", label, loaded ? @"YES" : @"NO", error.localizedDescription ?: @"<none>"]);
    return loaded;
}

void SpliceKitBRAWRegisterProfessionalWorkflowPlugins(NSMutableDictionary *details) {
    SpliceKitBRAWTrace(@"[register] professional workflow registration start");
    details[@"mediaExtensionsEnabled"] = @(((BOOL (*)(id, SEL))objc_msgSend)(
        objc_getClass("Flexo"),
        NSSelectorFromString(@"mediaExtensionsEnabled")));

    NSString *formatReaderBundlePath = SpliceKitBRAWBundlePath(@"FormatReaders/SpliceKitBRAWImport.bundle");
    NSString *videoDecoderBundlePath = SpliceKitBRAWBundlePath(@"Codecs/SpliceKitBRAWDecoder.bundle");
    NSString *formatReadersDirectory = SpliceKitBRAWBundlePath(@"FormatReaders");
    NSString *codecsDirectory = SpliceKitBRAWBundlePath(@"Codecs");
    details[@"formatReaderBundlePath"] = formatReaderBundlePath ?: (id)[NSNull null];
    details[@"videoDecoderBundlePath"] = videoDecoderBundlePath ?: (id)[NSNull null];
    details[@"formatReadersDirectoryPath"] = formatReadersDirectory ?: (id)[NSNull null];
    details[@"videoCodecsDirectoryPath"] = codecsDirectory ?: (id)[NSNull null];
    details[@"formatReaderBundleExists"] = @(formatReaderBundlePath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:formatReaderBundlePath]);
    details[@"videoDecoderBundleExists"] = @(videoDecoderBundlePath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:videoDecoderBundlePath]);
    details[@"formatReadersDirectoryExists"] = @(formatReadersDirectory.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:formatReadersDirectory]);
    details[@"videoCodecsDirectoryExists"] = @(codecsDirectory.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:codecsDirectory]);

    BOOL manuallyLoadedFormatReader = SpliceKitBRAWLoadBundleAtPath(formatReaderBundlePath, @"formatReader", details);
    BOOL manuallyLoadedVideoDecoder = SpliceKitBRAWLoadBundleAtPath(videoDecoderBundlePath, @"videoDecoder", details);
    details[@"manuallyLoadedFormatReaderBundle"] = @(manuallyLoadedFormatReader);
    details[@"manuallyLoadedVideoDecoderBundle"] = @(manuallyLoadedVideoDecoder);
    SpliceKitBRAWTrace([NSString stringWithFormat:@"[register] manual load reader=%@ decoder=%@",
                        manuallyLoadedFormatReader ? @"YES" : @"NO",
                        manuallyLoadedVideoDecoder ? @"YES" : @"NO"]);

    NSURL *formatReadersURL = SpliceKitBRAWDirectoryURL(@"FormatReaders");
    if (formatReadersURL) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[register] MTRegisterPluginFormatReaderBundleDirectory begin %@", formatReadersURL.path ?: @"<nil>"]);
        MTRegisterPluginFormatReaderBundleDirectory((__bridge CFURLRef)formatReadersURL);
        details[@"registeredFormatReaderBundleDirectory"] = @YES;
        SpliceKitBRAWTrace(@"[register] MTRegisterPluginFormatReaderBundleDirectory end");
    } else {
        details[@"registeredFormatReaderBundleDirectory"] = @NO;
    }

    NSURL *codecsURL = SpliceKitBRAWDirectoryURL(@"Codecs");
    if (codecsURL) {
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[register] VTRegisterVideoDecoderBundleDirectory begin %@", codecsURL.path ?: @"<nil>"]);
        VTRegisterVideoDecoderBundleDirectory((__bridge CFURLRef)codecsURL);
        details[@"registeredVideoDecoderBundleDirectory"] = @YES;
        SpliceKitBRAWTrace(@"[register] VTRegisterVideoDecoderBundleDirectory end");
    } else {
        details[@"registeredVideoDecoderBundleDirectory"] = @NO;
    }

    SpliceKitBRAWTrace(@"[register] MTRegisterProfessionalVideoWorkflowFormatReaders begin");
    MTRegisterProfessionalVideoWorkflowFormatReaders();
    details[@"registeredProfessionalFormatReaders"] = @YES;
    SpliceKitBRAWTrace(@"[register] MTRegisterProfessionalVideoWorkflowFormatReaders end");
    SpliceKitBRAWTrace(@"[register] VTRegisterProfessionalVideoWorkflowVideoDecoders begin");
    VTRegisterProfessionalVideoWorkflowVideoDecoders();
    details[@"registeredProfessionalVideoDecoders"] = @YES;
    SpliceKitBRAWTrace(@"[register] VTRegisterProfessionalVideoWorkflowVideoDecoders end");

    void *proCoreHandle = SpliceKitBRAWOpenProCoreHandle(details);
    if (!proCoreHandle) {
        return;
    }

    SpliceKitBRAWPCRegisterMediaExtensionFormatReadersFn registerMediaExtensionFormatReaders =
        (SpliceKitBRAWPCRegisterMediaExtensionFormatReadersFn)dlsym(
            proCoreHandle,
            "_Z49PCMediaPlugInsRegisterMediaExtensionFormatReadersv");
    details[@"proCoreRegisterMediaExtensionFormatReadersAvailable"] = @(registerMediaExtensionFormatReaders != NULL);
    if (registerMediaExtensionFormatReaders) {
        SpliceKitBRAWTrace(@"[register] ProCore media extension format reader registration begin");
        int64_t result = registerMediaExtensionFormatReaders();
        details[@"proCoreRegisterMediaExtensionFormatReadersResult"] = @(result);
        details[@"proCoreRegisterMediaExtensionFormatReadersCalled"] = @YES;
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[register] ProCore media extension format reader registration end result=%lld", result]);
    }

    SpliceKitBRAWPCRegisterFormatReadersFromAppBundleFn registerFormatReadersFromAppBundle =
        (SpliceKitBRAWPCRegisterFormatReadersFromAppBundleFn)dlsym(
            proCoreHandle,
            "_Z48PCMediaPlugInsRegisterFormatReadersFromAppBundleb");
    details[@"proCoreRegisterFormatReadersFromAppBundleAvailable"] = @(registerFormatReadersFromAppBundle != NULL);
    if (registerFormatReadersFromAppBundle) {
        SpliceKitBRAWTrace(@"[register] ProCore format reader registration begin");
        int64_t result = registerFormatReadersFromAppBundle(true);
        details[@"proCoreRegisterFormatReadersFromAppBundleResult"] = @(result);
        details[@"proCoreRegisterFormatReadersFromAppBundleCalled"] = @YES;
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[register] ProCore format reader registration end result=%lld", result]);
    }

    SpliceKitBRAWPCRegisterFormatReadersFromDirectoryFn registerFormatReadersFromDirectory =
        (SpliceKitBRAWPCRegisterFormatReadersFromDirectoryFn)dlsym(
            proCoreHandle,
            "_Z48PCMediaPlugInsRegisterFormatReadersFromDirectoryPK7__CFURLb");
    details[@"proCoreRegisterFormatReadersFromDirectoryAvailable"] = @(registerFormatReadersFromDirectory != NULL);
    if (registerFormatReadersFromDirectory && formatReadersURL) {
        SpliceKitBRAWTrace(@"[register] ProCore format reader directory registration begin");
        int64_t result = registerFormatReadersFromDirectory((__bridge CFURLRef)formatReadersURL, true);
        details[@"proCoreRegisterFormatReadersFromDirectoryResult"] = @(result);
        details[@"proCoreRegisterFormatReadersFromDirectoryCalled"] = @YES;
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[register] ProCore format reader directory registration end result=%lld", result]);
    }

    SpliceKitBRAWPCRegisterVideoCodecsFromAppBundleFn registerVideoCodecsFromAppBundle =
        (SpliceKitBRAWPCRegisterVideoCodecsFromAppBundleFn)dlsym(
            proCoreHandle,
            "_Z46PCMediaPlugInsRegisterVideoCodecsFromAppBundlePP14__CFDictionary");
    details[@"proCoreRegisterVideoCodecsFromAppBundleAvailable"] = @(registerVideoCodecsFromAppBundle != NULL);
    if (registerVideoCodecsFromAppBundle) {
        CFDictionaryRef codecNames = NULL;
        SpliceKitBRAWTrace(@"[register] ProCore video codec registration begin");
        int64_t result = registerVideoCodecsFromAppBundle(&codecNames);
        details[@"proCoreRegisterVideoCodecsFromAppBundleResult"] = @(result);
        if (codecNames) {
            NSDictionary *codecMap = (__bridge NSDictionary *)codecNames;
            details[@"proCoreCodecNameMapCount"] = @([codecMap count]);
            CFRelease(codecNames);
        }
        details[@"proCoreRegisterVideoCodecsFromAppBundleCalled"] = @YES;
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[register] ProCore video codec registration end result=%lld", result]);
    }

    SpliceKitBRAWPCRegisterVideoCodecsDirectoryFn registerVideoCodecsDirectory =
        (SpliceKitBRAWPCRegisterVideoCodecsDirectoryFn)dlsym(
            proCoreHandle,
            "_Z42PCMediaPlugInsRegisterVideoCodecsDirectoryPK7__CFURLbPP14__CFDictionary");
    details[@"proCoreRegisterVideoCodecsDirectoryAvailable"] = @(registerVideoCodecsDirectory != NULL);
    if (registerVideoCodecsDirectory && codecsURL) {
        CFDictionaryRef codecNames = NULL;
        SpliceKitBRAWTrace(@"[register] ProCore video codec directory registration begin");
        int64_t result = registerVideoCodecsDirectory((__bridge CFURLRef)codecsURL, true, &codecNames);
        details[@"proCoreRegisterVideoCodecsDirectoryResult"] = @(result);
        if (codecNames) {
            NSDictionary *codecMap = (__bridge NSDictionary *)codecNames;
            details[@"proCoreCodecDirectoryNameMapCount"] = @([codecMap count]);
            CFRelease(codecNames);
        }
        details[@"proCoreRegisterVideoCodecsDirectoryCalled"] = @YES;
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[register] ProCore video codec directory registration end result=%lld", result]);
    }

    // This is the registration FCP itself uses for its built-in and third-party codecs
    // (including Afterburner ProRes). If the decoder is not registered through this
    // path, FFCodecAvailability's CoreMediaMovieReader_Query::decoderIsAvailable
    // check returns false, and FFSourceVideoFig reports codecMissing.
    SpliceKitBRAWPCRegisterVideoCodecBundleInProcessFn registerVideoCodecBundle =
        (SpliceKitBRAWPCRegisterVideoCodecBundleInProcessFn)dlsym(
            proCoreHandle,
            "_Z47PCMediaPlugInsRegisterVideoCodecBundleInProcessP10__CFBundlePP14__CFDictionary");
    details[@"proCoreRegisterVideoCodecBundleInProcessAvailable"] = @(registerVideoCodecBundle != NULL);
    if (registerVideoCodecBundle && videoDecoderBundlePath.length > 0) {
        NSURL *bundleURL = [NSURL fileURLWithPath:videoDecoderBundlePath isDirectory:YES];
        CFBundleRef bundle = CFBundleCreate(kCFAllocatorDefault, (CFURLRef)bundleURL);
        if (bundle) {
            CFDictionaryRef codecNames = NULL;
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[register] ProCore register decoder bundle begin path=%@", videoDecoderBundlePath]);
            int64_t result = registerVideoCodecBundle(bundle, &codecNames);
            details[@"proCoreRegisterVideoCodecBundleInProcessResult"] = @(result);
            if (codecNames) {
                NSDictionary *codecMap = (__bridge NSDictionary *)codecNames;
                details[@"proCoreCodecBundleInProcessNameMapCount"] = @([codecMap count]);
                CFRelease(codecNames);
            }
            details[@"proCoreRegisterVideoCodecBundleInProcessCalled"] = @YES;
            SpliceKitBRAWTrace([NSString stringWithFormat:@"[register] ProCore register decoder bundle end result=%lld", result]);
            CFRelease(bundle);
        } else {
            details[@"proCoreRegisterVideoCodecBundleInProcessError"] = @"CFBundleCreate returned nil";
            SpliceKitBRAWTrace(@"[register] ProCore register decoder bundle CFBundleCreate failed");
        }
    }

    SpliceKitBRAWPCRegisterVideoCodecsFromPlugInsDirFn registerVideoCodecsFromPlugInsDir =
        (SpliceKitBRAWPCRegisterVideoCodecsFromPlugInsDirFn)dlsym(
            proCoreHandle,
            "_Z47PCMediaPlugInsRegisterVideoCodecsFromPlugInsDirPK7__CFURLPP14__CFDictionary");
    details[@"proCoreRegisterVideoCodecsFromPlugInsDirAvailable"] = @(registerVideoCodecsFromPlugInsDir != NULL);
    if (registerVideoCodecsFromPlugInsDir && codecsURL) {
        CFDictionaryRef codecNames = NULL;
        SpliceKitBRAWTrace(@"[register] ProCore register codecs from plugins dir begin");
        int64_t result = registerVideoCodecsFromPlugInsDir((__bridge CFURLRef)codecsURL, &codecNames);
        details[@"proCoreRegisterVideoCodecsFromPlugInsDirResult"] = @(result);
        if (codecNames) {
            NSDictionary *codecMap = (__bridge NSDictionary *)codecNames;
            details[@"proCoreCodecsFromPlugInsDirNameMapCount"] = @([codecMap count]);
            CFRelease(codecNames);
        }
        details[@"proCoreRegisterVideoCodecsFromPlugInsDirCalled"] = @YES;
        SpliceKitBRAWTrace([NSString stringWithFormat:@"[register] ProCore register codecs from plugins dir end result=%lld", result]);
    }

    dlclose(proCoreHandle);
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
            sSpliceKitBRAWOriginalProviderFigExtensionsIMP = method_setImplementation(
                extensionsMethod,
                (IMP)SpliceKitBRAWProviderFigExtensions);
        }
        if (shouldSwizzleUTIs && !sSpliceKitBRAWOriginalProviderFigUTIsIMP) {
            sSpliceKitBRAWOriginalProviderFigUTIsIMP = method_setImplementation(
                utisMethod,
                (IMP)SpliceKitBRAWProviderFigUTIs);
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

#if !(SPLICEKIT_HAS_BRAW_SDK)

SPLICEKIT_BRAW_EXTERN_C NSDictionary *SpliceKit_handleBRAWProbe(NSDictionary *params) {
    (void)params;
    return @{
        @"error": @"Blackmagic RAW SDK headers are not available at /Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Include/BlackmagicRawAPI.h",
    };
}

SPLICEKIT_BRAW_EXTERN_C NSDictionary *SpliceKit_handleBRAWDescribeImmersive(NSDictionary *params) {
    return SpliceKit_handleBRAWProbe(params);
}

SPLICEKIT_BRAW_EXTERN_C NSDictionary *SpliceKit_handleBRAWReadMotionSamples(NSDictionary *params) {
    return SpliceKit_handleBRAWProbe(params);
}

SPLICEKIT_BRAW_EXTERN_C NSString *SpliceKitBRAWResolveOriginalPathForPublic(NSString *path) {
    return path;
}

SPLICEKIT_BRAW_EXTERN_C void SpliceKit_installBRAWProviderShim(void) {
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKit_installBRAWUTITypeConformanceHook(void) {
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKit_installBRAWAVURLAssetMIMEHook(void) {
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C NSDictionary *SpliceKit_handleBRAWProviderProbe(NSDictionary *params) {
    (void)params;
    return @{
        @"error": @"Blackmagic RAW SDK headers are not available at /Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Include/BlackmagicRawAPI.h",
    };
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameBytes(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    uint32_t formatHint,
    uint32_t *outWidth,
    uint32_t *outHeight,
    uint32_t *outSizeBytes,
    void **outBytes)
{
    (void)pathRef; (void)frameIndex; (void)scaleHint; (void)formatHint;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    if (outSizeBytes) *outSizeBytes = 0;
    if (outBytes) *outBytes = nullptr;
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameBytesEye(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    int eyeIndex,
    uint32_t formatHint,
    uint32_t *outWidth,
    uint32_t *outHeight,
    uint32_t *outSizeBytes,
    void **outBytes)
{
    (void)pathRef; (void)frameIndex; (void)scaleHint; (void)eyeIndex; (void)formatHint;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    if (outSizeBytes) *outSizeBytes = 0;
    if (outBytes) *outBytes = nullptr;
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C void SpliceKitBRAW_ReleaseClip(CFStringRef pathRef) {
    (void)pathRef;
}

SPLICEKIT_BRAW_EXTERN_C void SpliceKitBRAW_SetRAWSettingsForPath(CFStringRef pathRef, CFDictionaryRef settingsRef) {
    (void)pathRef;
    (void)settingsRef;
}

SPLICEKIT_BRAW_EXTERN_C CFDictionaryRef SpliceKitBRAW_CopyRAWSettingsForPath(CFStringRef pathRef) {
    (void)pathRef;
    return nullptr;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_ReadClipMetadata(
    CFStringRef pathRef,
    uint32_t *outWidth,
    uint32_t *outHeight,
    float *outFrameRate,
    uint64_t *outFrameCount)
{
    (void)pathRef;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    if (outFrameRate) *outFrameRate = 0;
    if (outFrameCount) *outFrameCount = 0;
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameIntoPixelBuffer(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    CVPixelBufferRef destPixelBuffer,
    uint32_t *outWidth,
    uint32_t *outHeight)
{
    (void)pathRef; (void)frameIndex; (void)scaleHint; (void)destPixelBuffer;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_DecodeFrameIntoPixelBufferEye(
    CFStringRef pathRef,
    uint32_t frameIndex,
    uint32_t scaleHint,
    int eyeIndex,
    CVPixelBufferRef destPixelBuffer,
    uint32_t *outWidth,
    uint32_t *outHeight)
{
    (void)pathRef; (void)frameIndex; (void)scaleHint; (void)eyeIndex; (void)destPixelBuffer;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    return NO;
}

// The path registry is filled only by the AV hook in the SDK build, so without
// the SDK every lookup is a miss.
SPLICEKIT_BRAW_EXTERN_C NSString *SpliceKitBRAWLookupPathForFormatDescription(CMFormatDescriptionRef fd) {
    (void)fd;
    return nil;
}

SPLICEKIT_BRAW_EXTERN_C int SpliceKitBRAWLookupEyeForFormatDescription(CMFormatDescriptionRef fd) {
    (void)fd;
    return -1;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_GetScaledDimensions(
    CFStringRef pathRef,
    uint32_t scaleHint,
    uint32_t *outWidth,
    uint32_t *outHeight)
{
    (void)pathRef; (void)scaleHint;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_GetAudioMetadata(
    CFStringRef pathRef,
    uint32_t *outSampleRate,
    uint32_t *outChannelCount,
    uint32_t *outBitDepth,
    uint64_t *outSampleCount)
{
    (void)pathRef;
    if (outSampleRate) *outSampleRate = 0;
    if (outChannelCount) *outChannelCount = 0;
    if (outBitDepth) *outBitDepth = 0;
    if (outSampleCount) *outSampleCount = 0;
    return NO;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKitBRAW_ReadAudioSamples(
    CFStringRef pathRef,
    uint64_t startSample,
    uint32_t maxSampleCount,
    void *buffer,
    uint32_t bufferSizeBytes,
    uint32_t *outSamplesRead,
    uint32_t *outBytesRead)
{
    (void)pathRef; (void)startSample; (void)maxSampleCount;
    (void)buffer; (void)bufferSizeBytes;
    if (outSamplesRead) *outSamplesRead = 0;
    if (outBytesRead) *outBytesRead = 0;
    return NO;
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
