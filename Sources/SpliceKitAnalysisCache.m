#import "SpliceKitAnalysisCache.h"
#import <CommonCrypto/CommonDigest.h>
#import <errno.h>
#import <fcntl.h>
#import <limits.h>
#import <math.h>
#import <stdlib.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

static const uint64_t CacheSizeLimit = 256ULL * 1024 * 1024;

enum { CacheFormatVersion = 1, CacheKeyLength = CC_SHA256_DIGEST_LENGTH * 2 };

NSString *SpliceKitAnalysisCache_key(NSString *kind, NSString *mediaPath,
                                    NSDictionary *parameters, NSString *toolPath) {
    const char *path = mediaPath.fileSystemRepresentation;
    char resolved[PATH_MAX];
    struct stat media;
    if (!path || !realpath(path, resolved) || stat(resolved, &media) ||
        !S_ISREG(media.st_mode) || access(resolved, R_OK)) return nil;
    NSString *resolvedPath = @(resolved);
    if (!resolvedPath) return nil;

    id tool = NSNull.null;
    if (toolPath) {
        const char *toolName = toolPath.fileSystemRepresentation;
        struct stat info;
        if (!toolName || stat(toolName, &info) || !S_ISREG(info.st_mode) || access(toolName, R_OK)) return nil;
        tool = @[toolPath, @(info.st_size), @(info.st_mtimespec.tv_sec), @(info.st_mtimespec.tv_nsec)];
    }
    NSArray *identity = @[@(CacheFormatVersion), kind, resolvedPath, @(media.st_dev), @(media.st_ino),
        @(media.st_size), @(media.st_mtimespec.tv_sec), @(media.st_mtimespec.tv_nsec), parameters, tool];
    if (![NSJSONSerialization isValidJSONObject:identity]) return nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:identity options:NSJSONWritingSortedKeys error:NULL];
    if (!json || json.length > UINT32_MAX) return nil;

    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(json.bytes, (CC_LONG)json.length, digest);
    static const char digits[] = "0123456789abcdef";
    char hex[CacheKeyLength + 1];
    for (NSUInteger i = 0; i < sizeof(digest); i++) {
        hex[i * 2] = digits[digest[i] >> 4];
        hex[i * 2 + 1] = digits[digest[i] & 15];
    }
    hex[CacheKeyLength] = '\0';
    return @(hex);
}

static NSString *CacheDirectory(void) {
    static NSString *directory;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        directory = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/SpliceKit/analysis"];
    });
    return directory;
}

static BOOL CacheIsKey(const char *name) {
    if (!name) return NO;
    for (NSUInteger i = 0; i < CacheKeyLength; i++) {
        char c = name[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return NO;
    }
    return name[CacheKeyLength] == '\0';
}

static int CacheLock(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (fd < 0) return -1;
    int result;
    do { result = flock(fd, LOCK_EX); } while (result < 0 && errno == EINTR);
    if (result == 0) return fd;
    close(fd);
    return -1;
}

static BOOL CacheContainer(id value) {
    return [value isKindOfClass:NSArray.class] || [value isKindOfClass:NSDictionary.class];
}

// Binary plists store floating-point numbers as IEEE reals, without JSON decimal conversion.
// NSDecimalNumber is stored as the doubleValue used by analysis callers.
// An empty data object represents NSNull; other non-JSON values are not cached.
static id CacheConvertValue(id value, BOOL writing, NSUInteger depth) {
    if (depth == 512) return nil;
    if ([value isKindOfClass:NSArray.class]) {
        NSArray *array = value;
        NSMutableArray *converted = nil;
        for (NSUInteger i = 0; i < array.count; i++) {
            id item = array[i];
            id result = CacheConvertValue(item, writing, depth + 1);
            if (!result) return nil;
            if (item != result) {
                if (!converted) converted = [array mutableCopy];
                converted[i] = result;
            }
        }
        return converted ?: array;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSDictionary *dictionary = value;
        NSMutableDictionary *converted = nil;
        for (id key in dictionary) {
            if (![key isKindOfClass:NSString.class]) return nil;
            id item = dictionary[key];
            id result = CacheConvertValue(item, writing, depth + 1);
            if (!result) return nil;
            if (item != result) {
                if (!converted) converted = [dictionary mutableCopy];
                converted[key] = result;
            }
        }
        return converted ?: dictionary;
    }
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) {
        double number = [value doubleValue];
        if (!isfinite(number)) return nil;
        return writing && [value isKindOfClass:NSDecimalNumber.class] ? @(number) : value;
    }
    if (writing && value == NSNull.null) return NSData.data;
    if (!writing && [value isKindOfClass:NSData.class] && [value length] == 0) return NSNull.null;
    return nil;
}

@interface SpliceKitAnalysisCacheEntry : NSObject {
@public
    NSString *path;
    struct stat info;
}
@end

@implementation SpliceKitAnalysisCacheEntry
@end

static NSComparisonResult CacheCompareTimes(struct timespec a, struct timespec b) {
    if (a.tv_sec != b.tv_sec) return a.tv_sec < b.tv_sec ? NSOrderedAscending : NSOrderedDescending;
    if (a.tv_nsec != b.tv_nsec) return a.tv_nsec < b.tv_nsec ? NSOrderedAscending : NSOrderedDescending;
    return NSOrderedSame;
}

static void CacheTrim(void) {
    NSString *directory = CacheDirectory();
    int trimLock = CacheLock([directory stringByAppendingPathComponent:@".trim-lock"]);
    if (trimLock < 0) return;
    NSString *lockPath = [directory stringByAppendingPathComponent:@".lock"];
    BOOL rescan;
    do {
        @autoreleasepool {
            rescan = NO;
            uint64_t size = 0;
            NSMutableArray<SpliceKitAnalysisCacheEntry *> *entries = [NSMutableArray array];
            for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:directory error:NULL]) {
                if (!CacheIsKey(name.UTF8String)) continue;
                NSString *path = [directory stringByAppendingPathComponent:name];
                struct stat info;
                if (lstat(path.fileSystemRepresentation, &info) || !S_ISREG(info.st_mode)) continue;
                SpliceKitAnalysisCacheEntry *entry = [SpliceKitAnalysisCacheEntry new];
                entry->path = path;
                entry->info = info;
                [entries addObject:entry];
                size += info.st_size;
            }
            if (size <= CacheSizeLimit) break;
            [entries sortUsingComparator:^NSComparisonResult(SpliceKitAnalysisCacheEntry *a,
                                                               SpliceKitAnalysisCacheEntry *b) {
                return CacheCompareTimes(a->info.st_mtimespec, b->info.st_mtimespec);
            }];
            for (SpliceKitAnalysisCacheEntry *entry in entries) {
                // Keep the scan outside the access lock; don't remove an entry used or replaced since the scan.
                int lock = CacheLock(lockPath);
                if (lock < 0) break;
                const char *path = entry->path.fileSystemRepresentation;
                struct stat current;
                if (lstat(path, &current)) {
                    if (errno == ENOENT) size -= entry->info.st_size;
                } else if (current.st_dev != entry->info.st_dev || current.st_ino != entry->info.st_ino ||
                           current.st_size != entry->info.st_size ||
                           CacheCompareTimes(current.st_mtimespec, entry->info.st_mtimespec) != NSOrderedSame) {
                    rescan = YES;
                } else if (!unlink(path)) {
                    size -= current.st_size;
                }
                close(lock);
                if (size <= CacheSizeLimit) {
                    rescan = NO;
                    break;
                }
            }
        }
    } while (rescan);
    close(trimLock);
}

static void CacheScheduleTrim(void) {
    static dispatch_source_t source;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        source = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_ADD, 0, 0,
                                        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_event_handler(source, ^{ CacheTrim(); });
        dispatch_activate(source);
    });
    dispatch_source_merge_data(source, 1);
}

id SpliceKitAnalysisCache_get(NSString *key) {
    if (key.length != CacheKeyLength || !CacheIsKey(key.UTF8String)) return nil;
    NSString *directory = CacheDirectory();
    int lock = CacheLock([directory stringByAppendingPathComponent:@".lock"]);
    if (lock < 0) return nil;
    NSString *entry = [directory stringByAppendingPathComponent:key];
    const char *path = entry.fileSystemRepresentation;
    struct stat info;
    id value = nil;
    if (!lstat(path, &info)) {
        if (S_ISREG(info.st_mode) && info.st_size <= CacheSizeLimit) {
            NSData *data = [NSData dataWithContentsOfFile:entry options:0 error:NULL];
            if (data.length) {
                NSPropertyListFormat format;
                id stored = [NSPropertyListSerialization propertyListWithData:data
                    options:NSPropertyListImmutable format:&format error:NULL];
                if (CacheContainer(stored) && format == NSPropertyListBinaryFormat_v1_0) {
                    value = CacheConvertValue(stored, NO, 0);
                }
            }
        }
        if (value) utimensat(AT_FDCWD, path, NULL, 0);
        else unlink(path);
    }
    close(lock);
    return value;
}

void SpliceKitAnalysisCache_put(NSString *key, id value) {
    if (key.length != CacheKeyLength || !CacheIsKey(key.UTF8String) || !CacheContainer(value)) return;
    id stored = CacheConvertValue(value, YES, 0);
    if (!stored) return;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:stored
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (!data || data.length > CacheSizeLimit) return;

    NSString *directory = CacheDirectory();
    if (![NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES
                                                attributes:nil error:NULL]) return;
    int lock = CacheLock([directory stringByAppendingPathComponent:@".lock"]);
    if (lock < 0) return;
    BOOL written = [data writeToFile:[directory stringByAppendingPathComponent:key]
                             options:NSDataWritingAtomic error:NULL];
    close(lock);
    if (written) CacheScheduleTrim();
}
