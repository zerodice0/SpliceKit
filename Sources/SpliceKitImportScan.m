//
//  SpliceKitImportScan.m
//  Keep camera-volume scans and failed FxPlugs from slowing FCP down.
//
//  FCP treats any volume with a camera-card folder (DCIM, PRIVATE, ...) at its
//  root as a camera. For each one, -[FFMIORADVolume addClipsFromUnclaimedURLs]
//  asks MIO for every file on the volume and builds a clip for each file it can
//  open. A work drive that happens to contain a DCIM folder therefore gets
//  scanned in full, and nothing is drained until the scan ends.
//
//  1. -[MIORADVolume unclaimedURLs] enumerates only the card folders.
//  2. Temporary objects made while building one clip are drained per file.
//  3. +[FFProvider providerClassForUTIType:extension:] caches only matches, so
//     misses are remembered here.
//
//  MIO also scans every camera volume at launch, without the import window.
//
//  4. -[MP4RADClip initWithPath:device:] keeps its AVURLAsset, movie header
//     included, until the volume is ejected. It is released once the clip has
//     read its properties and reopened if someone asks for it.
//
//  Independent of camera volumes, but hit during the same launch window:
//
//  5. Motion waits until every FxPlug has loaded, 120 seconds at most, and the
//     first title or generator waits for Motion on the main thread. An FxPlug
//     that crashes while registering is never counted as finished, so that wait
//     always runs to the limit. It is counted here.
//

#import "SpliceKit.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <os/lock.h>
#import <string.h>
#import <time.h>

static NSString * const kImportScanWholeVolumeKey = @"SpliceKitImportScanWholeVolume";
static NSString * const kImportScanKeepAssetsKey = @"SpliceKitImportScanKeepMovieAssets";
static NSString * const kWaitForFailedFxPlugsKey = @"SpliceKitWaitForFailedFxPlugs";

static BOOL SpliceKitImportScan_hook(Class cls, SEL selector, IMP replacement,
                                     IMP *original, const char *label) {
    if (*original) return YES;
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!method) {
        SpliceKit_log(@"[ImportScan] %s not found; hook skipped", label);
        return NO;
    }
    // Set before swapping: other threads can enter the replacement immediately.
    *original = method_getImplementation(method);
    if (!SpliceKit_swizzleMethod(cls, selector, replacement)) {
        *original = NULL;
        SpliceKit_log(@"[ImportScan] %s could not be swizzled; hook skipped", label);
        return NO;
    }
    return YES;
}

// `types` is the method's encoding without stack offsets, with BOOL written as "B".
static BOOL SpliceKitImportScan_hasMethod(Class cls, SEL selector, const char *types) {
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    const char *encoding = method ? method_getTypeEncoding(method) : NULL;
    if (!encoding) return NO;
    for (; *encoding; encoding++) {
        if (*encoding >= '0' && *encoding <= '9') continue;
        char type = *encoding == 'c' ? 'B' : *encoding;
        if (type != *types) return NO;
        types++;
    }
    return *types == '\0';
}

#pragma mark - Card folder scan

static IMP sOrigUnclaimedURLs = NULL;
static Ivar sUnclaimedURLsIvar = NULL;
static Ivar sClaimedURLsIvar = NULL;
static ptrdiff_t sUseUnclaimedURLsOffset = 0;
static ptrdiff_t sIsUnmountingOffset = 0;

static BOOL *SpliceKitImportScan_flag(id volume, ptrdiff_t offset) {
    return (BOOL *)((uint8_t *)(__bridge void *)volume + offset);
}

static BOOL SpliceKitImportScan_isDirectory(NSURL *url) {
    NSNumber *isDirectory = nil;
    [url getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:NULL];
    return isDirectory.boolValue;
}

// "Contents" is an ordinary folder name, so require the layout the P2 plug-in checks.
static BOOL SpliceKitImportScan_isP2Contents(NSURL *url) {
    NSMutableSet<NSString *> *missing =
        [NSMutableSet setWithObjects:@"VIDEO", @"AUDIO", @"CLIP", @"ICON", nil];
    for (NSString *item in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:url.path error:NULL]) {
        NSString *name = item.uppercaseString;
        if ([name isEqualToString:@"AVCLIP"] || [name containsString:@"CLIPS"]) return YES;
        [missing removeObject:name];
        if (missing.count == 0) return YES;
    }
    return NO;
}

// Folder names FCP's bundled RAD plug-ins look for at the root of a volume.
static NSArray<NSURL *> *SpliceKitImportScan_cardFolders(NSURL *root) {
    static NSSet<NSString *> *cardNames;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cardNames = [NSSet setWithObjects:
            @"DCIM", @"PRIVATE", @"MP_ROOT", @"SD_VIDEO", @"M4ROOT",
            @"AVCHD", @"BDMV", @"BPAV", @"XDROOT", @"MSSONY", nil];
    });

    NSMutableArray<NSURL *> *folders = [NSMutableArray array];
    NSDirectoryEnumerator<NSURL *> *items = [[NSFileManager defaultManager]
        enumeratorAtURL:root
        includingPropertiesForKeys:@[NSURLIsDirectoryKey]
        options:NSDirectoryEnumerationSkipsSubdirectoryDescendants |
                NSDirectoryEnumerationSkipsPackageDescendants |
                NSDirectoryEnumerationSkipsHiddenFiles
        errorHandler:nil];
    for (NSURL *item in items) {
        NSString *name = item.lastPathComponent.uppercaseString;
        BOOL isContents = [name isEqualToString:@"CONTENTS"];
        if (!isContents && ![cardNames containsObject:name]) continue;
        if (!SpliceKitImportScan_isDirectory(item)) continue;
        if (isContents && !SpliceKitImportScan_isP2Contents(item)) continue;
        [folders addObject:item];
    }
    return folders;
}

// Same contract as MIO's version: returns a flat array of file URLs, or nil if
// the volume is unmounting. Files already claimed by a plug-in are left out, and
// returned files are marked claimed so a later call does not return them again.
static NSArray *SpliceKitImportScan_unclaimedURLs(id self, SEL _cmd) {
    NSArray *(*original)(id, SEL) = (NSArray *(*)(id, SEL))sOrigUnclaimedURLs;

    // After the first scan MIO only filters its stored list.
    if (*SpliceKitImportScan_flag(self, sUseUnclaimedURLsOffset) ||
        [[NSUserDefaults standardUserDefaults] boolForKey:kImportScanWholeVolumeKey]) {
        return original(self, _cmd);
    }

    NSMutableArray<NSURL *> *unclaimed = object_getIvar(self, sUnclaimedURLsIvar);
    NSMutableSet<NSURL *> *claimed = object_getIvar(self, sClaimedURLsIvar);
    NSString *path = SpliceKit_sendMsg(self, @selector(path));
    if (!unclaimed || !claimed || path.length == 0) return original(self, _cmd);

    NSArray<NSURL *> *folders = nil;
    NSMutableArray<NSURL *> *files = [NSMutableArray array];
    @autoreleasepool {
        folders = SpliceKitImportScan_cardFolders([NSURL fileURLWithPath:path]);
        for (NSURL *folder in folders) {
            NSDirectoryEnumerator<NSURL *> *items = [[NSFileManager defaultManager]
                enumeratorAtURL:folder
                includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                options:NSDirectoryEnumerationSkipsPackageDescendants |
                        NSDirectoryEnumerationSkipsHiddenFiles
                errorHandler:nil];
            for (NSURL *item in items) {
                if (*SpliceKitImportScan_flag(self, sIsUnmountingOffset)) return nil;
                if (!SpliceKitImportScan_isDirectory(item)) [files addObject:item];
            }
        }
    }
    if (folders.count == 0) return original(self, _cmd);

    NSArray *result = nil;
    // Same lock order as MIO: claimed set first, then the unclaimed list.
    @synchronized (claimed) {
        @synchronized (unclaimed) {
            for (NSURL *file in files) {
                if ([claimed containsObject:file]) continue;
                [unclaimed addObject:file];
                [claimed addObject:file];
            }
            // MIO hands out the live list and empties it on the next call. Copy
            // it so a second caller cannot mutate it while the first iterates.
            result = [unclaimed copy];
        }
    }
    *SpliceKitImportScan_flag(self, sUseUnclaimedURLsOffset) = YES;

    SpliceKit_log(@"[ImportScan] %@: scanned only card folders (%@) instead of the whole volume, %lu files",
                  path,
                  [[folders valueForKey:@"lastPathComponent"] componentsJoinedByString:@", "],
                  (unsigned long)result.count);
    return result;
}

static BOOL SpliceKitImportScan_findIvar(Class cls, const char *name, const char *types, Ivar *ivar) {
    *ivar = class_getInstanceVariable(cls, name);
    const char *encoding = *ivar ? ivar_getTypeEncoding(*ivar) : NULL;
    return encoding && encoding[0] != '\0' && strchr(types, encoding[0]) != NULL;
}

static BOOL SpliceKitImportScan_installCardFolderScan(void) {
    Class cls = objc_getClass("MIORADVolume");
    Ivar useUnclaimed = NULL, isUnmounting = NULL;
    // BOOL is encoded as "B" on arm64 and "c" on x86_64.
    if (!cls ||
        !SpliceKitImportScan_findIvar(cls, "_unclaimedURLs", "@", &sUnclaimedURLsIvar) ||
        !SpliceKitImportScan_findIvar(cls, "_pathPackClaimedURLs", "@", &sClaimedURLsIvar) ||
        !SpliceKitImportScan_findIvar(cls, "_useUnclaimedURLs", "Bc", &useUnclaimed) ||
        !SpliceKitImportScan_findIvar(cls, "_isUnmounting", "Bc", &isUnmounting)) {
        SpliceKit_log(@"[ImportScan] MIORADVolume layout not recognized; card folder scan skipped");
        return NO;
    }
    sUseUnclaimedURLsOffset = ivar_getOffset(useUnclaimed);
    sIsUnmountingOffset = ivar_getOffset(isUnmounting);
    return SpliceKitImportScan_hook(cls, NSSelectorFromString(@"unclaimedURLs"),
                                    (IMP)SpliceKitImportScan_unclaimedURLs,
                                    &sOrigUnclaimedURLs, "-[MIORADVolume unclaimedURLs]");
}

#pragma mark - Per-clip autorelease pool

static IMP sOrigAnchoredObject = NULL;

static id SpliceKitImportScan_anchoredObject(id self, SEL _cmd, id nodeData, BOOL *videoCodecMissing) {
    id clip = nil;  // strong, so it outlives the pool
    @autoreleasepool {
        clip = ((id (*)(id, SEL, id, BOOL *))sOrigAnchoredObject)(self, _cmd, nodeData, videoCodecMissing);
    }
    return clip;
}

#pragma mark - Provider miss cache

// Bounds memory when many distinct types are seen.
static const NSUInteger kProviderMissLimit = 4096;
// A miss can become a match without a provider registering, for example when a
// newly installed app declares the type. Expire misses so that is picked up.
static const uint64_t kProviderMissLifetimeNs = 60 * NSEC_PER_SEC;

static IMP sOrigProviderClassForUTIType = NULL;
static IMP sOrigRegisterProviderClass = NULL;

static os_unfair_lock sProviderMissLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *sProviderMisses;  // UTI -> extensions
static NSUInteger sProviderMissCount = 0;
static uint64_t sProviderMissStartNs = 0;
static uint64_t sProviderGeneration = 0;

// Call with sProviderMissLock held.
static void SpliceKitImportScan_clearProviderMisses(void) {
    [sProviderMisses removeAllObjects];
    sProviderMissCount = 0;
}

static Class SpliceKitImportScan_providerClassForUTIType(id self, SEL _cmd, NSString *uti, NSString *extension) {
    NSString *utiKey = uti ?: @"";
    NSString *extensionKey = extension ?: @"";
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);

    os_unfair_lock_lock(&sProviderMissLock);
    if (sProviderMissCount > 0 && now - sProviderMissStartNs > kProviderMissLifetimeNs) {
        SpliceKitImportScan_clearProviderMisses();
    }
    BOOL knownMiss = [sProviderMisses[utiKey] containsObject:extensionKey];
    uint64_t generation = sProviderGeneration;
    os_unfair_lock_unlock(&sProviderMissLock);
    if (knownMiss) return Nil;

    Class provider = Nil;
    @autoreleasepool {
        provider = ((Class (*)(id, SEL, NSString *, NSString *))sOrigProviderClassForUTIType)(
            self, _cmd, uti, extension);
    }
    if (provider) return provider;

    os_unfair_lock_lock(&sProviderMissLock);
    // Drop the result if a provider registered while the lookup was running.
    if (generation == sProviderGeneration) {
        if (sProviderMissCount >= kProviderMissLimit) SpliceKitImportScan_clearProviderMisses();
        if (sProviderMissCount == 0) sProviderMissStartNs = now;
        NSMutableSet<NSString *> *extensions = sProviderMisses[utiKey];
        if (!extensions) {
            extensions = [NSMutableSet set];
            sProviderMisses[utiKey] = extensions;
        }
        if (![extensions containsObject:extensionKey]) {
            [extensions addObject:[extensionKey copy]];
            sProviderMissCount++;
        }
    }
    os_unfair_lock_unlock(&sProviderMissLock);
    return Nil;
}

static void SpliceKitImportScan_registerProviderClass(id self, SEL _cmd, Class provider) {
    ((void (*)(id, SEL, Class))sOrigRegisterProviderClass)(self, _cmd, provider);
    os_unfair_lock_lock(&sProviderMissLock);
    sProviderGeneration++;
    SpliceKitImportScan_clearProviderMisses();
    os_unfair_lock_unlock(&sProviderMissLock);
}

static BOOL SpliceKitImportScan_installProviderMissCache(void) {
    if (!sProviderMisses) sProviderMisses = [NSMutableDictionary dictionary];
    Class cls = objc_getClass("FFProvider");
    Class meta = cls ? object_getClass(cls) : Nil;
    // The cache is only safe if registrations can invalidate it.
    return SpliceKitImportScan_hook(meta, NSSelectorFromString(@"_registerProviderClass:"),
                                    (IMP)SpliceKitImportScan_registerProviderClass,
                                    &sOrigRegisterProviderClass, "+[FFProvider _registerProviderClass:]") &&
           SpliceKitImportScan_hook(meta, NSSelectorFromString(@"providerClassForUTIType:extension:"),
                                    (IMP)SpliceKitImportScan_providerClassForUTIType,
                                    &sOrigProviderClassForUTIType,
                                    "+[FFProvider providerClassForUTIType:extension:]");
}

#pragma mark - Movie assets held by scanned clips

// Attached to a clip whose asset was released after it was scanned.
@interface SpliceKitImportScanAsset : NSObject {
@public
    __weak AVURLAsset *_asset;
}
@end
@implementation SpliceKitImportScanAsset
@end

typedef __attribute__((ns_returns_retained)) id (*SpliceKitImportScanClipInit)(
    __attribute__((ns_consumed)) id, SEL, NSString *, id);

static char kReleasedAssetKey;
static IMP sOrigMountPath = NULL;
static IMP sOrigClipInit = NULL;
static IMP sOrigClipAVAsset = NULL;
static IMP sOrigClipWillUnmount = NULL;
static ptrdiff_t sClipAssetOffset = 0;
static Ivar sClipDeviceIvar = NULL;
static Class sMP4ClipClass = Nil;

static __attribute__((ns_returns_retained)) id SpliceKitImportScan_clipInit(
    __attribute__((ns_consumed)) id self, SEL _cmd, NSString *path, id device) {
    id clip = nil;
    @autoreleasepool {  // the media reader used by the initializer retains the asset
        clip = ((SpliceKitImportScanClipInit)sOrigClipInit)(self, _cmd, path, device);
    }
    // Clips on iOS devices are a subclass and read through a resource loader.
    if (!clip || object_getClass(clip) != sMP4ClipClass || object_getIvar(clip, sClipDeviceIvar)) {
        return clip;
    }
    CFTypeRef *slot = (CFTypeRef *)((uint8_t *)(__bridge void *)clip + sClipAssetOffset);
    if (*slot) {
        objc_setAssociatedObject(clip, &kReleasedAssetKey, [SpliceKitImportScanAsset new],
                                 OBJC_ASSOCIATION_RETAIN);
        CFRelease(*slot);
        *slot = NULL;
    }
    return clip;
}

static id SpliceKitImportScan_clipAVAsset(id self, SEL _cmd) {
    SpliceKitImportScanAsset *released = objc_getAssociatedObject(self, &kReleasedAssetKey);
    if (!released) return ((id (*)(id, SEL))sOrigClipAVAsset)(self, _cmd);
    @synchronized (released) {
        AVURLAsset *asset = released->_asset;
        if (!asset) {
            NSURL *url = SpliceKit_sendMsg(self, @selector(URL));
            // Same arguments as the clip's initializer.
            asset = url ? [[AVURLAsset alloc] initWithURL:url options:nil] : nil;
            released->_asset = asset;
        }
        return asset;
    }
}

static void SpliceKitImportScan_clipWillUnmount(id self, SEL _cmd) {
    // The clip must not reopen files on a volume that is going away.
    objc_setAssociatedObject(self, &kReleasedAssetKey, nil, OBJC_ASSOCIATION_RETAIN);
    ((void (*)(id, SEL))sOrigClipWillUnmount)(self, _cmd);
}

static void SpliceKitImportScan_installClipAssetRelease(Class cls) {
    SEL initSelector = NSSelectorFromString(@"initWithPath:device:");
    SEL unmountSelector = NSSelectorFromString(@"willUnmount");
    Ivar asset = NULL;
    if (!SpliceKitImportScan_findIvar(cls, "_avAsset", "@", &asset) ||
        !SpliceKitImportScan_findIvar(cls, "_device", "@", &sClipDeviceIvar) ||
        !SpliceKitImportScan_hasMethod(cls, initSelector, "@@:@@") ||
        !SpliceKitImportScan_hasMethod(cls, @selector(avAsset), "@@:") ||
        !SpliceKitImportScan_hasMethod(cls, @selector(URL), "@@:") ||
        !SpliceKitImportScan_hasMethod(cls, unmountSelector, "v@:")) {
        SpliceKit_log(@"[ImportScan] MP4RADClip layout not recognized; clips keep their assets");
        return;
    }
    sClipAssetOffset = ivar_getOffset(asset);
    sMP4ClipClass = cls;
    // The initializer goes last: it is what makes the other two necessary.
    BOOL installed =
        SpliceKitImportScan_hook(cls, @selector(avAsset), (IMP)SpliceKitImportScan_clipAVAsset,
                                 &sOrigClipAVAsset, "-[MP4RADClip avAsset]") &&
        SpliceKitImportScan_hook(cls, unmountSelector, (IMP)SpliceKitImportScan_clipWillUnmount,
                                 &sOrigClipWillUnmount, "-[MP4RADClip willUnmount]") &&
        SpliceKitImportScan_hook(cls, initSelector, (IMP)SpliceKitImportScan_clipInit,
                                 &sOrigClipInit, "-[MP4RADClip initWithPath:device:]");
    if (installed) SpliceKit_log(@"[ImportScan] scanned MPEG-4 clips release their assets");
}

// MIO loads its plug-ins long after SpliceKit starts, but always before the
// first volume is mounted.
static BOOL SpliceKitImportScan_mountPath(id self, SEL _cmd, id path) {
    static dispatch_once_t once;
    Class clip = objc_getClass("MP4RADClip");
    if (clip) dispatch_once(&once, ^{ SpliceKitImportScan_installClipAssetRelease(clip); });
    return ((BOOL (*)(id, SEL, id))sOrigMountPath)(self, _cmd, path);
}

static BOOL SpliceKitImportScan_installMountHook(void) {
    if ([[NSUserDefaults standardUserDefaults] boolForKey:kImportScanKeepAssetsKey]) return NO;
    Class cls = objc_getClass("PluginLockPair");
    SEL selector = NSSelectorFromString(@"mountPath:");
    if (!SpliceKitImportScan_hasMethod(cls, selector, "B@:@")) {
        SpliceKit_log(@"[ImportScan] -[PluginLockPair mountPath:] not recognized; clips keep their assets");
        return NO;
    }
    return SpliceKitImportScan_hook(cls, selector, (IMP)SpliceKitImportScan_mountPath,
                                    &sOrigMountPath, "-[PluginLockPair mountPath:]");
}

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

static BOOL SpliceKitImportScan_installFailedFxPlugs(void) {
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

#pragma mark - Install

void SpliceKit_installImportScanHooks(void) {
    BOOL cardFolders = SpliceKitImportScan_installCardFolderScan();

    Class filmList = objc_getClass("FFOrganizerFilmListOutlineDataNode");
    BOOL clipPool = SpliceKitImportScan_hook(
        filmList ? object_getClass(filmList) : Nil,
        NSSelectorFromString(@"anchoredObjectWithFileSystemNodeData:videoCodecMissing:"),
        (IMP)SpliceKitImportScan_anchoredObject, &sOrigAnchoredObject,
        "+[FFOrganizerFilmListOutlineDataNode anchoredObjectWithFileSystemNodeData:videoCodecMissing:]");

    BOOL providerCache = SpliceKitImportScan_installProviderMissCache();

    BOOL releaseAssets = SpliceKitImportScan_installMountHook();
    BOOL failedFxPlugs = SpliceKitImportScan_installFailedFxPlugs();

    SpliceKit_log(@"[ImportScan] hooks: cardFolders=%d clipPool=%d providerMissCache=%d "
                  @"releaseAssets=%d failedFxPlugs=%d",
                  cardFolders, clipPool, providerCache, releaseAssets, failedFxPlugs);
}
