//
//  SpliceKitBRAWWorkflowPlugins.mm
//  Loads and registers professional workflow plugins and media extensions.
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

NSString *SpliceKitBRAWBundlePath(NSString *subpath) {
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
    Class flexo = objc_getClass("Flexo");
    SEL enabledSel = NSSelectorFromString(@"mediaExtensionsEnabled");
    details[@"mediaExtensionsEnabled"] = @([flexo respondsToSelector:enabledSel] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(flexo, enabledSel));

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
