//
//  SpliceKitBRAWAssetHooks.mm
//  Registers BRAW type conformance and redirects AVURLAsset requests, then associates format descriptions with original paths and eyes.
//

#import "SpliceKitBRAWInternal.h"

#if SPLICEKIT_HAS_BRAW_SDK

#pragma mark - UTI conformance + AVURLAsset MIME hooks

// .braw files end up with UTI com.blackmagic-design.braw-movie declared by Blackmagic
// RAW Player.app with conformsTo = public.data only. That makes AVFoundation treat
// them as non-media and never consult our MediaToolbox format reader. We lie about
// conformance and inject an MIME hint on AVURLAsset so MediaToolbox's extension-based
// matching wins.
static BOOL SpliceKitBRAWIsBRAWUTIString(NSString *identifier) {
    if (identifier.length == 0) return NO;
    return [identifier isEqualToString:@"com.blackmagic-design.braw-movie"] ||
           [identifier isEqualToString:@"com.blackmagic-design.braw2-movie"];
}

static BOOL SpliceKitBRAWShouldConformBRAWTo(NSString *targetIdentifier) {
    if (targetIdentifier.length == 0) return NO;
    // Only extend conformance to the media-related types that AVFoundation gates on.
    // We intentionally do NOT lie for arbitrary types to minimize blast radius.
    return [targetIdentifier isEqualToString:@"public.movie"] ||
           [targetIdentifier isEqualToString:@"public.audiovisual-content"] ||
           [targetIdentifier isEqualToString:@"public.video"] ||
           [targetIdentifier isEqualToString:@"public.content"];
}

static BOOL SpliceKitBRAWIsBRAWExtension(NSString *ext) {
    if (ext.length == 0) return NO;
    return [ext caseInsensitiveCompare:@"braw"] == NSOrderedSame;
}

static IMP sSpliceKitBRAWOriginalUTTypeConformsToIMP = NULL;
static IMP sSpliceKitBRAWOriginalAVURLAssetInitIMP = NULL;
static IMP sSpliceKitBRAWOriginalAVURLAssetClassMethodIMP = NULL;
static std::mutex sSpliceKitBRAWAssetHookInstallMutex;

typedef id (*SpliceKitBRAWAssetInitializer)(__attribute__((ns_consumed)) id, SEL, NSURL *, NSDictionary *)
    __attribute__((ns_returns_retained));

static BOOL SpliceKitBRAWUTTypeConformsToOverride(id self, SEL _cmd, id target) {
    NSString *selfID = nil;
    NSString *targetID = nil;
    @try {
        if ([self respondsToSelector:@selector(identifier)]) {
            selfID = ((NSString *(*)(id, SEL))objc_msgSend)(self, @selector(identifier));
        }
        if ([target respondsToSelector:@selector(identifier)]) {
            targetID = ((NSString *(*)(id, SEL))objc_msgSend)(target, @selector(identifier));
        }
    } @catch (NSException *exception) {
        // fall through
    }

    if (SpliceKitBRAWIsBRAWUTIString(selfID) && SpliceKitBRAWShouldConformBRAWTo(targetID)) {
        return YES;
    }

    return ((BOOL (*)(id, SEL, id))sSpliceKitBRAWOriginalUTTypeConformsToIMP)(self, _cmd, target);
}

// Global maps: CMFormatDescription pointer (as NSValue) -> NSString path, and
// (parallel map) FD pointer -> NSNumber(eyeIndex) for stereoscopic clips
// where each eye's FD carries a different 'seye' extension atom. Populated by
// the AV hook so the decoder can recover the source path + eye when the
// format description came from AVFoundation's QT reader (which has no BrwP
// atom). Keys retain the format description so pointers stay valid until we
// unregister. Eye map is populated only when the FD actually carries a seye
// atom — absent entries are implicit "monoscopic / unknown" (-1).
static NSMutableDictionary<NSValue *, NSString *> *sSpliceKitBRAWFormatDescriptionPathMap = nil;
static NSMutableDictionary<NSValue *, NSNumber *> *sSpliceKitBRAWFormatDescriptionEyeMap = nil;
static NSLock *sSpliceKitBRAWFormatDescriptionLock = nil;

static void SpliceKitBRAWInitializeFormatDescriptionRegistry(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sSpliceKitBRAWFormatDescriptionPathMap = [NSMutableDictionary dictionary];
        sSpliceKitBRAWFormatDescriptionEyeMap = [NSMutableDictionary dictionary];
        sSpliceKitBRAWFormatDescriptionLock = [[NSLock alloc] init];
    });
}

// Extract the eye index from a CMVideoFormatDescription's 'seye' extension
// atom. Returns -1 when absent (monoscopic / pre-stereo shim).
static int SpliceKitBRAWEyeIndexFromFormatDescription(CMFormatDescriptionRef fd) {
    if (!fd) return -1;
    CFDictionaryRef atoms = (CFDictionaryRef)CMFormatDescriptionGetExtension(
        fd, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    if (!atoms) return -1;
    CFDataRef seye = (CFDataRef)CFDictionaryGetValue(atoms, CFSTR("seye"));
    if (!seye || CFGetTypeID(seye) != CFDataGetTypeID()) return -1;
    if (CFDataGetLength(seye) < 1) return -1;
    const uint8_t *bytes = CFDataGetBytePtr(seye);
    return (int)bytes[0];
}

static void SpliceKitBRAWRegisterFormatDescriptionPath(CMFormatDescriptionRef fd, NSString *path) {
    if (!fd || path.length == 0) return;
    SpliceKitBRAWInitializeFormatDescriptionRegistry();
    int eye = SpliceKitBRAWEyeIndexFromFormatDescription(fd);
    CFRetain(fd);  // Keep it alive while we track it
    [sSpliceKitBRAWFormatDescriptionLock lock];
    NSValue *key = [NSValue valueWithPointer:fd];
    if (!sSpliceKitBRAWFormatDescriptionPathMap[key]) {
        sSpliceKitBRAWFormatDescriptionPathMap[key] = path;
        if (eye >= 0) {
            sSpliceKitBRAWFormatDescriptionEyeMap[key] = @(eye);
        }
    } else {
        CFRelease(fd);  // Didn't insert, so balance retain
    }
    [sSpliceKitBRAWFormatDescriptionLock unlock];
    if (eye >= 0) {
        SpliceKitBRAWTrace([NSString stringWithFormat:
            @"[av-hook] registered FD %p path=%@ eye=%d", fd, path, eye]);
    }
}

SPLICEKIT_BRAW_EXTERN_C NSString *SpliceKitBRAWLookupPathForFormatDescription(CMFormatDescriptionRef fd) {
    if (!fd) return nil;
    SpliceKitBRAWInitializeFormatDescriptionRegistry();

    [sSpliceKitBRAWFormatDescriptionLock lock];
    // Exact pointer match only. CFEqual-based fallback is unsafe here: two
    // different .braw clips with identical sample descriptions (same codec,
    // dimensions, extension atoms) compare equal but map to different files,
    // so a fallback could silently bind the decoder to the wrong clip. If the
    // pointer misses, the AV hook (or future per-track registration) needs to
    // cover that path — we'd rather fail loudly than decode the wrong file.
    NSValue *pointerKey = [NSValue valueWithPointer:fd];
    NSString *result = sSpliceKitBRAWFormatDescriptionPathMap[pointerKey];
    [sSpliceKitBRAWFormatDescriptionLock unlock];

    if (!result) {
        SpliceKitBRAWTrace([NSString stringWithFormat:
            @"[av-hook] FD %p not in registry; no fallback — returning nil", fd]);
    }
    return result;
}

// Return the eye index (0=left, 1=right) for a registered stereo FD, or -1
// if the FD is monoscopic / unregistered. Used by the VT decoder to pick
// which eye to request from the BRAW SDK's immersive video interface.
SPLICEKIT_BRAW_EXTERN_C int SpliceKitBRAWLookupEyeForFormatDescription(CMFormatDescriptionRef fd) {
    if (!fd) return -1;
    SpliceKitBRAWInitializeFormatDescriptionRegistry();
    [sSpliceKitBRAWFormatDescriptionLock lock];
    NSValue *key = [NSValue valueWithPointer:fd];
    NSNumber *eye = sSpliceKitBRAWFormatDescriptionEyeMap[key];
    [sSpliceKitBRAWFormatDescriptionLock unlock];
    return eye ? eye.intValue : -1;
}

static NSUInteger SpliceKitBRAWWalkAssetTracks(id asset, NSString *path) {
    NSUInteger registered = 0;
    @try {
        NSArray *tracks = [asset respondsToSelector:@selector(tracks)] ?
            ((NSArray *(*)(id, SEL))objc_msgSend)(asset, @selector(tracks)) : nil;
        for (id track in tracks) {
            if (![track respondsToSelector:@selector(formatDescriptions)]) continue;
            NSArray *fds = ((NSArray *(*)(id, SEL))objc_msgSend)(track, @selector(formatDescriptions));
            for (id fd in fds) {
                CMFormatDescriptionRef fdRef = (__bridge CMFormatDescriptionRef)fd;
                if (!fdRef) continue;
                if (CMFormatDescriptionGetMediaType(fdRef) == kCMMediaType_Video) {
                    FourCharCode subType = CMFormatDescriptionGetMediaSubType(fdRef);
                    if (subType == 'brxq' || subType == 'braw' || subType == 'brst' ||
                        subType == 'brvn' || subType == 'brs2' || subType == 'brxh') {
                        SpliceKitBRAWRegisterFormatDescriptionPath(fdRef, path);
                        registered++;
                    }
                }
            }
        }
    } @catch (NSException *exception) {
        // ignore
    }
    return registered;
}

static void SpliceKitBRAWRegisterAssetTracks(id asset, NSString *path) {
    if (!asset || path.length == 0) return;

    NSUInteger registered = SpliceKitBRAWWalkAssetTracks(asset, path);

    // AVFoundation can return an empty tracks array at init time when the
    // underlying container hasn't been parsed yet. Ask the asset to finish
    // loading "tracks" asynchronously and re-register once done, so late-binding
    // format descriptions end up in the path map instead of hitting the lookup
    // and returning nil.
    if (registered == 0 && [asset respondsToSelector:@selector(loadValuesAsynchronouslyForKeys:completionHandler:)]) {
        @try {
            void (^completion)(void) = ^{
                NSUInteger n = SpliceKitBRAWWalkAssetTracks(asset, path);
                if (n > 0) {
                    SpliceKitBRAWTrace([NSString stringWithFormat:
                        @"[av-hook] deferred-registered %lu track FD(s) for %@",
                        (unsigned long)n, path]);
                }
            };
            ((void (*)(id, SEL, NSArray *, id))objc_msgSend)(
                asset,
                @selector(loadValuesAsynchronouslyForKeys:completionHandler:),
                @[@"tracks"],
                completion);
        } @catch (NSException *exception) {
            // ignore
        }
    }
}

// Inject AVURLAssetOverrideMIMETypeKey=video/quicktime so AVFoundation parses
// .braw as QuickTime. This works for brxq/brst; brvn and unknown variants are
// silently dropped by AVFoundation's video track filter. Disable with
// SPLICEKIT_BRAW_MIME_OFF=1 in the environment for debugging.
static BOOL SpliceKitBRAWMIMEOverrideEnabled() {
    static BOOL value;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *off = getenv("SPLICEKIT_BRAW_MIME_OFF");
        value = (off && (off[0] == '1' || off[0] == 'y' || off[0] == 'Y')) ? NO : YES;
    });
    return value;
}

// Redirect to a fourcc-shim URL if the real file's stsd fourcc is one
// AVFoundation won't accept. Also returns the path we should register FDs
// against — always the original.
static NSURL *SpliceKitBRAWMaybeRewriteBRAWURL(NSURL *url, NSString **outOriginalPath) {
    *outOriginalPath = url.path;
    NSString *shim = SpliceKitBRAWEnsureFourCCShim(url.path);
    if (!shim) return url;
    NSURL *shimURL = [NSURL fileURLWithPath:shim];
    SpliceKitBRAWTrace([NSString stringWithFormat:@"[av-hook] redirecting %@ -> shim %@", url.path, shim]);
    return shimURL;
}

static __attribute__((ns_returns_retained)) id SpliceKitBRAWAVURLAssetInitOverride(
    __attribute__((ns_consumed)) id self, SEL _cmd, NSURL *url, NSDictionary *options) {
    NSDictionary *effectiveOptions = options;
    NSURL *effectiveURL = url;
    NSString *registrationPath = url.path;
    BOOL isBRAW = NO;
    @try {
        if ([url isKindOfClass:[NSURL class]] && url.isFileURL) {
            NSString *ext = url.pathExtension ?: @"";
            if (SpliceKitBRAWIsBRAWExtension(ext)) {
                isBRAW = YES;
                if (SpliceKitBRAWMIMEOverrideEnabled()) {
                    NSMutableDictionary *modified = options ? [options mutableCopy] : [NSMutableDictionary dictionary];
                    if (!modified[AVURLAssetOverrideMIMETypeKey]) {
                        modified[AVURLAssetOverrideMIMETypeKey] = @"video/quicktime";
                        SpliceKitBRAWTrace([NSString stringWithFormat:@"[av-hook] initWithURL:options: injecting MIME override for %@", url.path]);
                    }
                    effectiveOptions = modified;
                    effectiveURL = SpliceKitBRAWMaybeRewriteBRAWURL(url, &registrationPath);
                } else {
                    SpliceKitBRAWTrace([NSString stringWithFormat:@"[av-hook] initWithURL:options: saw .braw, letting AVAsset fail for %@", url.path]);
                }
            }
        }
    } @catch (NSException *exception) {
        effectiveOptions = options;
        effectiveURL = url;
    }

    id result = ((SpliceKitBRAWAssetInitializer)sSpliceKitBRAWOriginalAVURLAssetInitIMP)(self, _cmd, effectiveURL, effectiveOptions);

    if (isBRAW && result && SpliceKitBRAWMIMEOverrideEnabled()) {
        // Register tracks against the ORIGINAL path, so the VT decoder's host
        // lookup resolves to the real file (not the fourcc-patched shim).
        SpliceKitBRAWRegisterAssetTracks(result, registrationPath);
    }
    return result;
}

static id SpliceKitBRAWAVURLAssetClassMethodOverride(id self, SEL _cmd, NSURL *url, NSDictionary *options) {
    NSDictionary *effectiveOptions = options;
    NSURL *effectiveURL = url;
    NSString *registrationPath = url.path;
    BOOL isBRAW = NO;
    @try {
        if ([url isKindOfClass:[NSURL class]] && url.isFileURL) {
            NSString *ext = url.pathExtension ?: @"";
            if (SpliceKitBRAWIsBRAWExtension(ext)) {
                isBRAW = YES;
                if (SpliceKitBRAWMIMEOverrideEnabled()) {
                    NSMutableDictionary *modified = options ? [options mutableCopy] : [NSMutableDictionary dictionary];
                    if (!modified[AVURLAssetOverrideMIMETypeKey]) {
                        modified[AVURLAssetOverrideMIMETypeKey] = @"video/quicktime";
                        SpliceKitBRAWTrace([NSString stringWithFormat:@"[av-hook] +URLAssetWithURL:options: injecting MIME override for %@", url.path]);
                    }
                    effectiveOptions = modified;
                    effectiveURL = SpliceKitBRAWMaybeRewriteBRAWURL(url, &registrationPath);
                }
            }
        }
    } @catch (NSException *exception) {
        effectiveOptions = options;
        effectiveURL = url;
    }

    id result = ((id (*)(id, SEL, NSURL *, NSDictionary *))sSpliceKitBRAWOriginalAVURLAssetClassMethodIMP)(self, _cmd, effectiveURL, effectiveOptions);

    if (isBRAW && result && SpliceKitBRAWMIMEOverrideEnabled()) {
        SpliceKitBRAWRegisterAssetTracks(result, registrationPath);
    }
    return result;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKit_installBRAWUTITypeConformanceHook(void) {
    std::lock_guard<std::mutex> lock(sSpliceKitBRAWAssetHookInstallMutex);
    if (sSpliceKitBRAWOriginalUTTypeConformsToIMP) return YES;

    Class utTypeClass = objc_getClass("UTType");
    if (!utTypeClass) {
        SpliceKitBRAWTrace(@"[uti-hook] UTType class unavailable");
        return NO;
    }

    Method conformsMethod = class_getInstanceMethod(utTypeClass, @selector(conformsToType:));
    if (!conformsMethod) {
        SpliceKitBRAWTrace(@"[uti-hook] UTType conformsToType: method not found");
        return NO;
    }

    sSpliceKitBRAWOriginalUTTypeConformsToIMP = method_getImplementation(conformsMethod);
    method_setImplementation(conformsMethod, (IMP)SpliceKitBRAWUTTypeConformsToOverride);
    SpliceKitBRAWTrace(@"[uti-hook] installed -[UTType conformsToType:] swizzle");
    return sSpliceKitBRAWOriginalUTTypeConformsToIMP != NULL;
}

SPLICEKIT_BRAW_EXTERN_C BOOL SpliceKit_installBRAWAVURLAssetMIMEHook(void) {
    std::lock_guard<std::mutex> lock(sSpliceKitBRAWAssetHookInstallMutex);
    Class cls = objc_getClass("AVURLAsset");
    if (!cls) {
        SpliceKitBRAWTrace(@"[av-hook] AVURLAsset class unavailable");
        return NO;
    }

    if (!sSpliceKitBRAWOriginalAVURLAssetInitIMP) {
        Method initMethod = class_getInstanceMethod(cls, @selector(initWithURL:options:));
        if (initMethod) {
            sSpliceKitBRAWOriginalAVURLAssetInitIMP = method_getImplementation(initMethod);
            method_setImplementation(initMethod, (IMP)SpliceKitBRAWAVURLAssetInitOverride);
            SpliceKitBRAWTrace(@"[av-hook] installed -[AVURLAsset initWithURL:options:] swizzle");
        } else {
            SpliceKitBRAWTrace(@"[av-hook] -[AVURLAsset initWithURL:options:] not found");
        }
    }

    if (!sSpliceKitBRAWOriginalAVURLAssetClassMethodIMP) {
        Method classMethod = class_getClassMethod(cls, @selector(URLAssetWithURL:options:));
        if (classMethod) {
            sSpliceKitBRAWOriginalAVURLAssetClassMethodIMP = method_getImplementation(classMethod);
            method_setImplementation(classMethod, (IMP)SpliceKitBRAWAVURLAssetClassMethodOverride);
            SpliceKitBRAWTrace(@"[av-hook] installed +[AVURLAsset URLAssetWithURL:options:] swizzle");
        } else {
            SpliceKitBRAWTrace(@"[av-hook] +[AVURLAsset URLAssetWithURL:options:] not found");
        }
    }

    return (sSpliceKitBRAWOriginalAVURLAssetInitIMP != NULL) ||
           (sSpliceKitBRAWOriginalAVURLAssetClassMethodIMP != NULL);
}

#endif
