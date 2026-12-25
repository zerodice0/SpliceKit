//
//  SpliceKitClassIndex.m
//  Keeps the sorted names of all loaded classes, so a class search does not rebuild them.
//

#import "SpliceKit.h"
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <os/lock.h>
#include <stdatomic.h>
#include <string.h>

typedef struct {
    __unsafe_unretained NSString *name;
    NSUInteger offset;
    uint64_t characters[2];
} SpliceKitClassIndexEntry;

typedef struct {
    NSArray<NSString *> *names;
    NSData *index;
    NSData *foldedNames;
    unsigned int classCount;
} SpliceKitClassSnapshot;

static _Atomic uintptr_t sClassImageGeneration;

static void SpliceKit_classImageChanged(__unused const struct mach_header *header, __unused intptr_t slide) {
    atomic_fetch_add_explicit(&sClassImageGeneration, 1, memory_order_relaxed);
}

static BOOL SpliceKit_foldPrintableASCII(char *out, const char *text, size_t length, uint64_t mask[2]) {
    for (size_t i = 0; i < length; i++) {
        unsigned char c = (unsigned char)text[i];
        if (c < ' ' || c > '~') return NO;
        if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
        out[i] = (char)c;
        mask[c >> 6] |= UINT64_C(1) << (c & 63);
    }
    out[length] = '\0';
    return YES;
}

static SpliceKitClassSnapshot SpliceKit_buildClassSnapshot(void) {
    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:count];
    for (unsigned int i = 0; i < count; i++) {
        @try {
            const char *name = class_getName(classes[i]);
            if (name && *name) {
                NSString *nameStr = @(name);
                if (nameStr) [names addObject:nameStr];
            }
        } @catch (NSException *e) {
            // Some Swift classes and partially loaded bundles have unusable names.
        }
    }
    free(classes);
    [names sortUsingSelector:@selector(compare:)];

    NSMutableData *index = [NSMutableData dataWithLength:names.count * sizeof(SpliceKitClassIndexEntry)];
    SpliceKitClassIndexEntry *entries = index.mutableBytes;
    NSMutableData *folded = [NSMutableData dataWithCapacity:names.count * 32];
    NSUInteger i = 0;
    for (NSString *name in names) {
        entries[i].name = name;
        NSUInteger start = folded.length;
        const char *utf8 = name.UTF8String;
        size_t length = strlen(utf8);
        [folded increaseLengthBy:length + 1];
        char *bytes = (char *)folded.mutableBytes + start;
        if (SpliceKit_foldPrintableASCII(bytes, utf8, length, entries[i].characters)) {
            entries[i].offset = start;
        } else {
            entries[i].offset = NSNotFound;
            folded.length = start;
        }
        i++;
    }
    return (SpliceKitClassSnapshot){ [names copy], index, folded, count };
}

static SpliceKitClassSnapshot SpliceKit_loadedClassSnapshot(void) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static SpliceKitClassSnapshot snapshot;
    static const uintptr_t *runtimeGeneration;
    static uintptr_t cachedRuntimeGeneration, cachedImageGeneration;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        runtimeGeneration = dlsym(RTLD_DEFAULT, "objc_debug_realized_class_generation_count");
        if (runtimeGeneration) {
            _dyld_register_func_for_add_image(SpliceKit_classImageChanged);
            _dyld_register_func_for_remove_image(SpliceKit_classImageChanged);
        }
    });

    os_unfair_lock_lock(&lock);
    @try {
        if (runtimeGeneration) {
            uintptr_t images = atomic_load_explicit(&sClassImageGeneration, memory_order_relaxed);
            uintptr_t runtime = __atomic_load_n(runtimeGeneration, __ATOMIC_RELAXED);
            if (!snapshot.names || images != cachedImageGeneration || runtime != cachedRuntimeGeneration) {
                // New images can contain unrealized classes. Realize them before sampling
                // the generation; later changes then invalidate the newly built snapshot.
                if (!snapshot.names || images != cachedImageGeneration) {
                    (void)objc_getClassList(NULL, 0);
                    runtime = __atomic_load_n(runtimeGeneration, __ATOMIC_RELAXED);
                }
                snapshot = SpliceKit_buildClassSnapshot();
                cachedImageGeneration = images;
                cachedRuntimeGeneration = runtime;
            }
        } else if (!snapshot.names || snapshot.classCount != (unsigned int)objc_getClassList(NULL, 0)) {
            snapshot = SpliceKit_buildClassSnapshot();
        }
        return snapshot;
    } @finally {
        os_unfair_lock_unlock(&lock);
    }
}

NSArray *SpliceKit_allLoadedClasses(void) {
    return SpliceKit_loadedClassSnapshot().names;
}

NSArray *SpliceKit_loadedClassesMatching(NSString *filter) {
    SpliceKitClassSnapshot snapshot = SpliceKit_loadedClassSnapshot();
    NSUInteger length = filter.length;
    if (!length) return snapshot.names;

    char needle[256];
    uint64_t required[2] = {0};
    if (length >= sizeof(needle) ||
        ![filter getCString:needle maxLength:sizeof(needle) encoding:NSASCIIStringEncoding] ||
        !SpliceKit_foldPrintableASCII(needle, needle, length, required)) {
        NSPredicate *predicate = [NSPredicate predicateWithFormat:@"SELF CONTAINS[cd] %@", filter];
        return [snapshot.names filteredArrayUsingPredicate:predicate];
    }

    // Printable ASCII only needs case folding. Ask Foundation about other names.
    const SpliceKitClassIndexEntry *entries = snapshot.index.bytes;
    const char *folded = snapshot.foldedNames.bytes;
    // Keep the array that owns the indexed strings alive through bulk result creation.
    NSArray *names __attribute__((objc_precise_lifetime)) = snapshot.names;
    NSUInteger count = names.count, hits = 0;
    NSPredicate *predicate = nil;
    NSString * __unsafe_unretained local[256];
    NSString * __unsafe_unretained *matches = local;
    NSUInteger capacity = sizeof(local) / sizeof(*local);
    for (NSUInteger i = 0; i < count; i++) {
        const SpliceKitClassIndexEntry *entry = entries + i;
        if (entry->offset == NSNotFound) {
            if (!predicate) predicate = [NSPredicate predicateWithFormat:@"SELF CONTAINS[cd] %@", filter];
            if (![predicate evaluateWithObject:entry->name]) continue;
        } else if ((entry->characters[0] & required[0]) != required[0] ||
                   (entry->characters[1] & required[1]) != required[1] ||
                   (length > 1 && !strstr(folded + entry->offset, needle))) {
            continue;
        }
        if (hits == capacity) {
            matches = (NSString * __unsafe_unretained *)malloc(count * sizeof(*matches));
            memcpy((void *)matches, local, sizeof(local));
            capacity = count;
        }
        matches[hits++] = entry->name;
    }
    NSArray *result = [NSArray arrayWithObjects:matches count:hits];
    if (matches != local) free(matches);
    return result;
}
