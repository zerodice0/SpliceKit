//
//  SpliceKitRuntimeExport.m
//  Caches loaded Objective-C images, symbols, and demangled names for runtime exports.
//

#import "SpliceKitServerInternal.h"

@implementation SpliceKitRuntimeImage



@end

@implementation SpliceKitRuntimeSymbol



@end

@implementation SpliceKitRuntimeSnapshot

- (void)dealloc {
    if (symbols) CFRelease(symbols);
}

@end

static uint64_t sRuntimeImageGeneration;
static os_unfair_lock sRuntimeCacheLock = OS_UNFAIR_LOCK_INIT;
static SpliceKitRuntimeSnapshot *sRuntimeSnapshot;

static void SpliceKit_runtimeObjCImageLoaded(const struct mach_header *header) {
    __atomic_fetch_add(&sRuntimeImageGeneration, 1, __ATOMIC_SEQ_CST);
}

static void SpliceKit_runtimeImageChanged(const struct mach_header *header, intptr_t slide) {
    SpliceKit_runtimeObjCImageLoaded(header);
}

static uint64_t SpliceKit_runtimeImageGeneration(void) {
    return __atomic_load_n(&sRuntimeImageGeneration, __ATOMIC_SEQ_CST);
}

BOOL SpliceKit_runtimeSnapshotIsCurrent(SpliceKitRuntimeSnapshot *snapshot) {
    // dyld can notify removal before updating the image list.
    return snapshot->imageCount == _dyld_image_count()
        && snapshot->generation == SpliceKit_runtimeImageGeneration();
}

static SpliceKitRuntimeSnapshot *SpliceKit_runtimeSnapshot(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Registration replays existing images before we read the first generation.
        _dyld_register_func_for_add_image(SpliceKit_runtimeImageChanged);
        _dyld_register_func_for_remove_image(SpliceKit_runtimeImageChanged);
        // dyld's add notification can precede ObjC's image fixups.
        objc_addLoadImageFunc(SpliceKit_runtimeObjCImageLoaded);
    });

    for (;;) @autoreleasepool {
        uint64_t generation = SpliceKit_runtimeImageGeneration();
        uint32_t count = _dyld_image_count();
        os_unfair_lock_lock(&sRuntimeCacheLock);
        SpliceKitRuntimeSnapshot *cached = sRuntimeSnapshot;
        os_unfair_lock_unlock(&sRuntimeCacheLock);
        if (cached && cached->generation == generation && cached->imageCount == count
            && generation == SpliceKit_runtimeImageGeneration()) return cached;
        NSMutableArray *images = [NSMutableArray arrayWithCapacity:count];
        for (uint32_t i = 0; i < count; i++) {
            const char *name = _dyld_get_image_name(i);
            if (!name) continue;
            SpliceKitRuntimeImage *image = [SpliceKitRuntimeImage new];
            image->path = @(name);
            image->name = image->path.lastPathComponent;
            image->index = i;
            [images addObject:image];
        }

        SpliceKitRuntimeSnapshot *snapshot = [SpliceKitRuntimeSnapshot new];
        snapshot->generation = generation;
        snapshot->imageCount = count;
        snapshot->images = images;
        snapshot->symbols = CFDictionaryCreateMutable(NULL, 0, NULL, &kCFTypeDictionaryValueCallBacks);

        if (count != _dyld_image_count()) continue;
        os_unfair_lock_lock(&sRuntimeCacheLock);
        // Do not overwrite a snapshot another request published during this build.
        SpliceKitRuntimeSnapshot *previous __attribute__((objc_precise_lifetime)) = sRuntimeSnapshot;
        if (previous == cached && generation == SpliceKit_runtimeImageGeneration()) {
            sRuntimeSnapshot = snapshot;
        }
        SpliceKitRuntimeSnapshot *published = sRuntimeSnapshot;
        os_unfair_lock_unlock(&sRuntimeCacheLock);
        if (published && SpliceKit_runtimeSnapshotIsCurrent(published)) return published;
    }
}

NSArray<NSString *> *SpliceKit_runtimeImageClasses(SpliceKitRuntimeSnapshot *snapshot,
                                                         SpliceKitRuntimeImage *image) {
    if (snapshot->generation != SpliceKit_runtimeImageGeneration()) return @[];

    os_unfair_lock_lock(&sRuntimeCacheLock);
    NSArray *cached = image->classNames;
    os_unfair_lock_unlock(&sRuntimeCacheLock);
    if (cached) return cached;

    // Preserve the runtime's per-image class order and exact membership, including Swift classes.
    unsigned int count = 0;
    const char **names = objc_copyClassNamesForImage(image->path.UTF8String, &count);
    NSMutableArray *classes = count ? [NSMutableArray arrayWithCapacity:count] : nil;
    for (unsigned int i = 0; i < count; i++) {
        [classes addObject:@(names[i])];
    }
    free(names);

    os_unfair_lock_lock(&sRuntimeCacheLock);
    if (!image->classNames && snapshot->generation == SpliceKit_runtimeImageGeneration()) {
        image->classNames = classes ?: @[];
    }
    cached = image->classNames;
    os_unfair_lock_unlock(&sRuntimeCacheLock);
    return cached ?: @[];
}

BOOL SpliceKit_runtimeImageMatches(SpliceKitRuntimeImage *image, NSString *filter) {
    return !filter || [image->name localizedCaseInsensitiveContainsString:filter]
                   || [image->path localizedCaseInsensitiveContainsString:filter];
}

SpliceKitRuntimeSymbol *SpliceKit_runtimeSymbol(SpliceKitRuntimeSnapshot *snapshot, IMP imp) {
    const void *key = (const void *)imp;
    os_unfair_lock_lock(&sRuntimeCacheLock);
    SpliceKitRuntimeSymbol *cached = (__bridge SpliceKitRuntimeSymbol *)
        CFDictionaryGetValue(snapshot->symbols, key);
    os_unfair_lock_unlock(&sRuntimeCacheLock);
    if (cached) return cached;

    SpliceKitRuntimeSymbol *symbol = [SpliceKitRuntimeSymbol new];
    symbol->address = [NSString stringWithFormat:@"0x%lx", (unsigned long)imp];
    Dl_info info;
    if (dladdr(key, &info)) {
        if (info.dli_fname) symbol->image = [@(info.dli_fname) lastPathComponent];
        if (info.dli_sname) symbol->name = @(info.dli_sname);
        if (info.dli_saddr) {
            symbol->symbolAddress = info.dli_saddr == key ? symbol->address
                : [NSString stringWithFormat:@"0x%lx", (unsigned long)info.dli_saddr];
        }
    }

    os_unfair_lock_lock(&sRuntimeCacheLock);
    if (snapshot->generation == SpliceKit_runtimeImageGeneration()) {
        cached = (__bridge SpliceKitRuntimeSymbol *)CFDictionaryGetValue(snapshot->symbols, key);
        if (!cached) CFDictionarySetValue(snapshot->symbols, key, (__bridge const void *)symbol);
    }
    os_unfair_lock_unlock(&sRuntimeCacheLock);
    return cached ?: symbol;
}

NSString *SpliceKit_runtimeDemangledSymbol(SpliceKitRuntimeSnapshot *snapshot,
                                                  SpliceKitRuntimeSymbol *symbol,
                                                  SpliceKitSwiftDemangler demangler) {
    if (!demangler || (![symbol->name hasPrefix:@"$s"] && ![symbol->name hasPrefix:@"_$s"])) return nil;

    os_unfair_lock_lock(&sRuntimeCacheLock);
    BOOL cached = symbol->demangler == demangler;
    NSString *demangled = symbol->demangled;
    os_unfair_lock_unlock(&sRuntimeCacheLock);
    if (cached) return demangled;

    const char *raw = symbol->name.UTF8String;
    char *result = demangler(raw[0] == '_' ? raw + 1 : raw, 0, NULL, NULL, 0);
    demangled = result ? @(result) : nil;
    free(result);

    os_unfair_lock_lock(&sRuntimeCacheLock);
    if (snapshot->generation == SpliceKit_runtimeImageGeneration()) {
        symbol->demangler = demangler;
        symbol->demangled = demangled;
    }
    os_unfair_lock_unlock(&sRuntimeCacheLock);
    return demangled;
}

NSDictionary *SpliceKit_withRuntimeSnapshot(
    NSDictionary *params, NSDictionary *(*handler)(NSDictionary *, SpliceKitRuntimeSnapshot *)) {
    for (;;) @autoreleasepool {
        SpliceKitRuntimeSnapshot *snapshot = SpliceKit_runtimeSnapshot();
        NSDictionary *result = handler(params, snapshot);
        if (result && SpliceKit_runtimeSnapshotIsCurrent(snapshot)) return result;
    }
}
