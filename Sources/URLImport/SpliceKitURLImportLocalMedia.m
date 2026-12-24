//
//  SpliceKitURLImportLocalMedia.m
//  Produces cached, compatible shadow files for local import.
//

#import "SpliceKitURLImportInternal.h"
#import <libkern/OSByteOrder.h>
#import <stdio.h>
#import <sys/mount.h>

static NSString * const kTranscodeRequiresImport = @"This file must be imported before it can be transcoded.";

@interface SpliceKitURLImportShadow : NSObject
@property (nonatomic, copy) NSString *version;
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, copy) NSString *error;
@property (nonatomic) NSTimeInterval failedAt;
@end
@implementation SpliceKitURLImportShadow
@end

@interface SpliceKitURLImportShadowWork : NSObject
@property (nonatomic, strong) dispatch_group_t done;
@property (atomic, strong) SpliceKitURLImportShadow *result;
@property (atomic) NSTimeInterval activity;
@end
@implementation SpliceKitURLImportShadowWork
@end

static NSCache<NSString *, SpliceKitURLImportShadow *> *sShadows;
static NSMutableDictionary<NSString *, SpliceKitURLImportShadowWork *> *sPreparing;
static NSOperationQueue *sShadowWorkers;
static SpliceKitURLImportShadowWork *sWorkerActivity;

static NSTimeInterval SpliceKitURLImportUptime(void) {
    return NSProcessInfo.processInfo.systemUptime;
}

static void SpliceKitURLImportMarkProgress(SpliceKitURLImportShadowWork *work) {
    NSTimeInterval now = SpliceKitURLImportUptime();
    work.activity = now;
    sWorkerActivity.activity = now;
}

static void SpliceKitURLImportEnsureShadowState(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sShadows = [[NSCache alloc] init];
        sShadows.countLimit = 2048;
        sPreparing = [NSMutableDictionary dictionary];
        sWorkerActivity = [[SpliceKitURLImportShadowWork alloc] init];
        sShadowWorkers = [[NSOperationQueue alloc] init];
        sShadowWorkers.name = @"com.splicekit.local-media";
        sShadowWorkers.maxConcurrentOperationCount = 4;
        sShadowWorkers.qualityOfService = NSQualityOfServiceUserInitiated;
    });
}

static NSString *SpliceKitURLImportLocalSourcePath(NSURL *url) {
    if (![url isKindOfClass:[NSURL class]] || !url.isFileURL || url.hasDirectoryPath) return nil;
    NSString *ext = url.pathExtension.lowercaseString;
    if (![@[@"mkv", @"webm", @"mk3d", @"mka", @"mp4", @"mov", @"m4v"] containsObject:ext]) {
        return nil;
    }
    static NSString *shadowPrefix;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shadowPrefix = [SpliceKitURLImportNormalizedDirectoryPath() stringByAppendingString:@"/"]; });
    NSString *path = url.path;
    return path.length && ![path hasPrefix:shadowPrefix] ? path : nil;
}

static NSString *SpliceKitURLImportSourceVersion(NSString *path) {
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return nil;
    return [NSString stringWithFormat:@"%lld:%lld:%ld", (long long)st.st_size,
            (long long)st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec];
}

static NSString *SpliceKitURLImportShadowName(NSString *path, NSString *version) {
    NSString *key = [NSString stringWithFormat:@"shadow-v2|%@|%@", path, version];
    uint64_t hash = 5381;
    for (const unsigned char *p = (const unsigned char *)key.UTF8String; *p; p++) {
        hash = (hash * 33) ^ *p;
    }
    return [NSString stringWithFormat:@"%@.%016llx.mp4",
        SpliceKitURLImportSanitizeFilename(path.lastPathComponent.stringByDeletingPathExtension),
        (unsigned long long)hash];
}

static BOOL SpliceKitURLImportIsShadowFile(NSString *path) {
    struct stat st;
    return stat(path.fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0;
}

static NSURL *SpliceKitURLImportExistingShadow(NSString *path, NSString *version) {
    if (!version) return nil;
    NSString *shadow = [SpliceKitURLImportNormalizedDirectoryPath()
        stringByAppendingPathComponent:SpliceKitURLImportShadowName(path, version)];
    return SpliceKitURLImportIsShadowFile(shadow) ? [NSURL fileURLWithPath:shadow] : nil;
}

static BOOL SpliceKitURLImportReadAt(int fd, off_t offset, void *buffer, size_t length) {
    unsigned char *bytes = buffer;
    while (length > 0) {
        ssize_t n = pread(fd, bytes, length, offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        bytes += n;
        offset += n;
        length -= n;
    }
    return YES;
}

typedef struct {
    BOOL sawSampleEntry;
    BOOL needsPreparation;
    BOOL writeTag;
    BOOL retagged;
} SpliceKitURLImportMP4Scan;

static BOOL SpliceKitURLImportScanBoxes(int fd, off_t start, off_t end, unsigned depth,
                                        unsigned *budget, SpliceKitURLImportMP4Scan *scan) {
    // Follow only the sample description path; media data is never scanned.
    static const uint32_t boxes[] = {'moov', 'trak', 'mdia', 'minf', 'stbl', 'stsd'};
    while (end - start >= 8) {
        if (*budget == 0) return NO;
        --*budget;
        unsigned char header[8];
        if (!SpliceKitURLImportReadAt(fd, start, header, sizeof(header))) return NO;
        uint64_t size = OSReadBigInt32(header, 0);
        uint32_t type = OSReadBigInt32(header, 4);
        off_t headerSize = sizeof(header);
        if (size == 1) {
            unsigned char extended[8];
            if (end - start < 16 || !SpliceKitURLImportReadAt(fd, start + 8, extended, sizeof(extended))) return NO;
            size = OSReadBigInt64(extended, 0);
            headerSize += sizeof(extended);
        } else if (size == 0) {
            size = (uint64_t)(end - start);
        }
        if (size < (uint64_t)headerSize || size > (uint64_t)(end - start)) return NO;
        off_t next = start + (off_t)size;
        if (depth < sizeof(boxes) / sizeof(boxes[0]) && type == boxes[depth]) {
            off_t payload = start + headerSize;
            if (type == 'stsd') payload += 8; // Full box flags and entry count.
            if (payload > next || !SpliceKitURLImportScanBoxes(fd, payload, next, depth + 1, budget, scan)) return NO;
        } else if (depth == sizeof(boxes) / sizeof(boxes[0])) {
            scan->sawSampleEntry = YES;
            if (type == 'hev1' || type == 'vp09' || type == 'vp08') {
                scan->needsPreparation = YES;
                if (!scan->writeTag) return YES;
            }
            if (type == 'hev1' && scan->writeTag) {
                ssize_t wrote;
                do { wrote = pwrite(fd, "hvc1", 4, start + 4); } while (wrote < 0 && errno == EINTR);
                if (wrote != 4) return NO;
                scan->retagged = YES;
            }
        }
        if (!scan->writeTag && scan->needsPreparation) return YES;
        start = next;
    }
    return YES;
}

static BOOL SpliceKitURLImportIsMP4Family(NSString *path) {
    NSString *ext = path.pathExtension.lowercaseString;
    return [ext isEqualToString:@"mp4"] || [ext isEqualToString:@"m4v"] || [ext isEqualToString:@"mov"];
}

static BOOL SpliceKitURLImportMP4NeedsPreparation(NSString *path) {
    if ([NSThread isMainThread]) {
        struct statfs volume;
        if (statfs(path.fileSystemRepresentation, &volume) != 0 || !(volume.f_flags & MNT_LOCAL)) return YES;
    }
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return YES;
    struct stat st;
    unsigned budget = 128;
    SpliceKitURLImportMP4Scan scan = {0};
    BOOL parsed = fstat(fd, &st) == 0 && S_ISREG(st.st_mode) &&
        SpliceKitURLImportScanBoxes(fd, 0, st.st_size, 0, &budget, &scan);
    close(fd);
    return !parsed || !scan.sawSampleEntry || scan.needsPreparation;
}

static BOOL SpliceKitURLImportRetagMP4HEVCInPlace(NSString *sourcePath, NSString *temporaryPath) {
    const char *destination = temporaryPath.fileSystemRepresentation;
    if (clonefile(sourcePath.fileSystemRepresentation, destination, 0) != 0) return NO;
    int fd = open(destination, O_RDWR | O_CLOEXEC);
    if (fd < 0) return NO;
    struct stat st;
    unsigned budget = 10000;
    SpliceKitURLImportMP4Scan scan = {.writeTag = YES};
    BOOL ok = fstat(fd, &st) == 0 &&
        SpliceKitURLImportScanBoxes(fd, 0, st.st_size, 0, &budget, &scan) &&
        scan.retagged && fsync(fd) == 0;
    close(fd);
    return ok;
}

static NSURL *SpliceKitURLImportBuildShadow(NSString *path, NSString *version, BOOL refresh,
                                           SpliceKitURLImportShadowWork *work, NSString **outError) {
    NSURL *existing = SpliceKitURLImportExistingShadow(path, version);
    if (existing) return existing;
    BOOL mp4 = SpliceKitURLImportIsMP4Family(path);
    if (!refresh && mp4 && !SpliceKitURLImportMP4NeedsPreparation(path)) return nil;

    SpliceKitURLImportService *service = [SpliceKitURLImportService sharedService];
    NSDictionary *info = [service inspectLocalMediaAtPath:path];
    if (info[@"error"] && mp4) {
        info = [service inspectMediaAtPath:path];
    }
    if (info[@"error"]) {
        *outError = info[@"error"];
        return nil;
    }
    NSString *mode = info[@"normalizationMode"];
    BOOL remux = SpliceKitURLImportNormalizationModeUsesStreamCopy(mode);
    BOOL transcode = [mode isEqualToString:@"transcode"];
    if (transcode && !refresh) {
        *outError = kTranscodeRequiresImport;
        return nil;
    }
    if (!remux && !transcode) {
        if (mp4 && ![info[@"hasVideo"] boolValue] && SpliceKitURLImportMP4NeedsPreparation(path)) {
            *outError = @"Could not read the source video to prepare it for Final Cut.";
        }
        return nil;
    }

    NSString *directory = SpliceKitURLImportSharedNormalizedDirectory();
    NSString *shadow = [directory stringByAppendingPathComponent:SpliceKitURLImportShadowName(path, version)];
    NSString *temporary = [directory stringByAppendingPathComponent:[NSString stringWithFormat:
        @".shadow-%@.mp4", [NSUUID UUID].UUIDString]];
    @try {
        BOOL retagged = [info[@"videoCodec"] isEqual:@"hev1"] &&
            [info[@"videoHasExtradata"] boolValue] && SpliceKitURLImportRetagMP4HEVCInPlace(path, temporary);
        if (!retagged) {
            NSString *ffmpeg = SpliceKitURLImportFFmpegPath();
            if (!ffmpeg.length) {
                *outError = @"SpliceKit could not find ffmpeg to normalize this media.";
                return nil;
            }
            NSArray *args = remux ? SpliceKitURLImportRemuxArguments(path, temporary, info) : @[
                @"-nostdin", @"-hide_banner", @"-nostats", @"-progress", @"pipe:1", @"-y", @"-i", path,
                @"-map", @"0:v:0?", @"-map", @"0:a:0?", @"-c:v", @"libx264", @"-pix_fmt", @"yuv420p",
                @"-c:a", @"aac", @"-movflags", @"+faststart", temporary,
            ];
            if (!args) {
                *outError = @"Could not determine a canonical frame rate for this file.";
                return nil;
            }
            if (!SpliceKitURLImportRunTool(ffmpeg, args, 600, YES, nil, ^(NSData *data) {
                SpliceKitURLImportMarkProgress(work);
            }, outError)) return nil;
            SpliceKitURLImportMarkProgress(work);
            NSDictionary *prepared = [service inspectLocalMediaAtPath:temporary];
            if (prepared[@"error"]) prepared = [service inspectMediaAtPath:temporary];
            BOOL hasRequiredStream = [info[@"hasVideo"] boolValue] ? [prepared[@"hasVideo"] boolValue] :
                [prepared[@"hasAudio"] boolValue];
            if (prepared[@"error"] || !hasRequiredStream) {
                *outError = prepared[@"error"] ?: @"Normalized media is missing a readable stream.";
                return nil;
            }
        }
        if (!SpliceKitURLImportIsShadowFile(temporary)) {
            *outError = @"Media normalization returned no playable file.";
            return nil;
        }
        if (![version isEqualToString:SpliceKitURLImportSourceVersion(path)]) {
            *outError = @"The source changed during media normalization.";
            return nil;
        }
        if (renamex_np(temporary.fileSystemRepresentation, shadow.fileSystemRepresentation, RENAME_EXCL) != 0 &&
            !(errno == EEXIST && SpliceKitURLImportIsShadowFile(shadow))) {
            *outError = @"Could not publish the normalized media file.";
            return nil;
        }
        return [NSURL fileURLWithPath:shadow];
    } @finally {
        unlink(temporary.fileSystemRepresentation);
    }
}

static BOOL SpliceKitURLImportValidShadow(SpliceKitURLImportShadow *cached, NSString *version) {
    return !cached.error && [cached.version isEqualToString:version] &&
        (!cached.url || SpliceKitURLImportIsShadowFile(cached.url.path));
}

static SpliceKitURLImportShadowWork *SpliceKitURLImportPreparePath(NSString *path, BOOL refresh) {
    SpliceKitURLImportEnsureShadowState();
    SpliceKitURLImportShadowWork *work;
    SpliceKitURLImportShadow *cached;
    @synchronized (sPreparing) {
        work = sPreparing[path];
        if (work) return work;
        cached = [sShadows objectForKey:path];
        if (!refresh && cached.error && SpliceKitURLImportUptime() - cached.failedAt < 5) return nil;
        work = [[SpliceKitURLImportShadowWork alloc] init];
        work.done = dispatch_group_create();
        dispatch_group_enter(work.done);
        sPreparing[path] = work;
    }
    [sShadowWorkers addOperationWithBlock:^{
        SpliceKitURLImportMarkProgress(work);
        SpliceKitURLImportShadow *result = [[SpliceKitURLImportShadow alloc] init];
        @try {
            result.version = SpliceKitURLImportSourceVersion(path);
            if (result.version) {
                if (SpliceKitURLImportValidShadow(cached, result.version)) {
                    result = cached;
                } else {
                    NSString *error = nil;
                    result.url = SpliceKitURLImportBuildShadow(path, result.version, refresh, work, &error);
                    result.error = error;
                    if (error && ![error isEqualToString:kTranscodeRequiresImport]) {
                        SpliceKit_log(@"[VP9Import] %@: %@", path, error);
                    }
                }
            } else {
                result.error = @"The source file could not be opened.";
            }
        } @catch (NSException *exception) {
            result.error = exception.reason ?: @"Media preparation failed.";
            SpliceKit_log(@"[VP9Import] %@: %@", path, result.error);
        } @finally {
            if (result.error) result.failedAt = SpliceKitURLImportUptime();
            SpliceKitURLImportMarkProgress(work);
            @synchronized (sPreparing) {
                [sShadows setObject:result forKey:path];
                work.result = result;
                [sPreparing removeObjectForKey:path];
            }
            dispatch_group_leave(work.done);
        }
    }];
    return work;
}

static NSString * const kSpliceKitPreparedURLs = @"SpliceKitPreparedImportURLs";

BOOL SpliceKitURLImportIsResuming(void) {
    return NSThread.currentThread.threadDictionary[kSpliceKitPreparedURLs] != nil;
}

NSDictionary<NSURL *, NSURL *> *SpliceKitURLImportFreshRewrites(NSDictionary<NSURL *, NSURL *> *map) {
    NSMutableDictionary *fresh = nil;
    for (NSURL *source in map) {
        NSURL *shadow = map[source];
        NSString *version = SpliceKitURLImportSourceVersion(source.path);
        if (version && [shadow.lastPathComponent isEqualToString:SpliceKitURLImportShadowName(source.path, version)] &&
            SpliceKitURLImportIsShadowFile(shadow.path)) continue;
        if (!fresh) fresh = [map mutableCopy];
        [fresh removeObjectForKey:source];
    }
    return fresh ?: map;
}

void SpliceKitURLImportWithPreparedURLs(NSDictionary<NSURL *, NSURL *> *ready, dispatch_block_t work) {
    NSMutableDictionary *thread = NSThread.currentThread.threadDictionary;
    id previous = thread[kSpliceKitPreparedURLs];
    thread[kSpliceKitPreparedURLs] = ready ?: @{};
    @try { work(); }
    @finally { thread[kSpliceKitPreparedURLs] = previous; }
}

NSURL *SpliceKitURLImport_CachedLocalURL(NSURL *url, BOOL warmCache) {
    NSString *path = SpliceKitURLImportLocalSourcePath(url);
    if (!path) return url;
    NSDictionary *ready = NSThread.currentThread.threadDictionary[kSpliceKitPreparedURLs];
    NSURL *prepared = ready[url];
    if (prepared) return prepared;
    SpliceKitURLImportEnsureShadowState();
    SpliceKitURLImportShadow *cached = [sShadows objectForKey:path];
    NSString *version = cached ? SpliceKitURLImportSourceVersion(path) : nil;
    if (SpliceKitURLImportValidShadow(cached, version)) return cached.url ?: url;

    if (!SpliceKitURLImportIsMP4Family(path) || ((warmCache || ready) && SpliceKitURLImportMP4NeedsPreparation(path))) {
        NSURL *shadow = SpliceKitURLImportExistingShadow(path, version ?: SpliceKitURLImportSourceVersion(path));
        if (shadow) return shadow;
        if (warmCache && !ready) SpliceKitURLImportPreparePath(path, NO);
    }
    return url;
}

static BOOL SpliceKitURLImportIsDirectory(NSURL *url) {
    if (![url isKindOfClass:[NSURL class]] || !url.isFileURL) return NO;
    if (url.hasDirectoryPath) return YES;
    struct stat st;
    return stat(url.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode);
}

BOOL SpliceKitURLImportPlanLocalURLs(NSArray *urls, NSDictionary<NSURL *, NSURL *> **outReady) {
    BOOL pending = NO;
    NSMutableDictionary *ready = nil;
    for (NSURL *url in urls) {
        if (SpliceKitURLImportIsDirectory(url)) {
            pending = YES;
            continue;
        }
        NSString *path = SpliceKitURLImportLocalSourcePath(url);
        if (!path) continue;
        SpliceKitURLImportEnsureShadowState();
        NSString *version = SpliceKitURLImportSourceVersion(path);
        SpliceKitURLImportShadow *cached = [sShadows objectForKey:path];
        NSURL *shadow = nil;
        if (SpliceKitURLImportValidShadow(cached, version)) {
            shadow = cached.url;
        } else if (!SpliceKitURLImportIsMP4Family(path) || SpliceKitURLImportMP4NeedsPreparation(path)) {
            shadow = SpliceKitURLImportExistingShadow(path, version);
            if (!shadow) pending = YES;
        }
        if (shadow) {
            if (!ready) ready = [NSMutableDictionary dictionary];
            ready[url] = shadow;
        }
    }
    if (outReady) *outReady = ready;
    return pending;
}

NSDictionary<NSURL *, NSURL *> *SpliceKitURLImportPrepareLocalURLs(NSArray *urls, NSString **outError) {
    if ([NSThread isMainThread]) {
        if (outError) *outError = @"Local media preparation must run off the main thread.";
        return @{};
    }
    NSMutableOrderedSet<NSURL *> *files = [NSMutableOrderedSet orderedSet];
    __block NSString *firstError = nil;
    __block NSUInteger failures = 0;
    for (NSURL *url in urls) {
        if (!SpliceKitURLImportIsDirectory(url)) {
            if (SpliceKitURLImportLocalSourcePath(url)) [files addObject:url];
            continue;
        }
        NSDirectoryEnumerator<NSURL *> *enumerator = [[NSFileManager defaultManager] enumeratorAtURL:url
            includingPropertiesForKeys:@[NSURLIsRegularFileKey]
            options:NSDirectoryEnumerationSkipsHiddenFiles | NSDirectoryEnumerationSkipsPackageDescendants
            errorHandler:^BOOL(NSURL *entry, NSError *error) {
                if (!firstError) firstError = error.localizedDescription;
                failures++;
                return YES;
            }];
        for (NSURL *entry in enumerator) {
            if (!SpliceKitURLImportLocalSourcePath(entry)) continue;
            NSNumber *regular = nil;
            if ([entry getResourceValue:&regular forKey:NSURLIsRegularFileKey error:NULL] && regular.boolValue) {
                [files addObject:entry];
            }
        }
    }
    NSMutableDictionary<NSURL *, SpliceKitURLImportShadowWork *> *jobs = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSURL *, NSURL *> *rewrites = [NSMutableDictionary dictionary];
    for (NSURL *url in files) {
        NSDictionary *ready = nil;
        if (SpliceKitURLImportPlanLocalURLs(@[url], &ready)) {
            jobs[url] = SpliceKitURLImportPreparePath(url.path, YES);
        } else if (ready[url]) {
            rewrites[url] = ready[url];
        }
    }

    NSTimeInterval began = SpliceKitURLImportUptime();
    for (NSURL *url in files) {
        SpliceKitURLImportShadowWork *work = jobs[url];
        if (!work) continue;
        NSString *error = nil;
        SpliceKitURLImportShadow *result;
        do {
            while (dispatch_group_wait(work.done, dispatch_time(DISPATCH_TIME_NOW, 5LL * NSEC_PER_SEC)) != 0) {
                NSTimeInterval activity = work.activity ?: MAX(began, sWorkerActivity.activity);
                if (SpliceKitURLImportUptime() - activity > 660) {
                    error = @"Media preparation stopped making progress.";
                    break;
                }
            }
            result = work.result;
            // An explicit import may have joined an already running preview.
        } while (!error && [result.error isEqualToString:kTranscodeRequiresImport] &&
                 (work = SpliceKitURLImportPreparePath(url.path, YES)));
        if (result.url) rewrites[url] = result.url;
        else if ((error = error ?: result.error)) {
            if (!firstError) firstError = [NSString stringWithFormat:@"%@: %@", url.lastPathComponent, error];
            failures++;
        }
    }
    if (outError && firstError) {
        *outError = failures > 1 ? [NSString stringWithFormat:@"%lu files could not be prepared. %@",
                                                   (unsigned long)failures, firstError] : firstError;
    }
    return rewrites;
}

NSURL *SpliceKitURLImport_PrepareLocalURL(NSURL *url, NSString **outError) {
    if (!url) return nil;
    if ([NSThread isMainThread]) return SpliceKitURLImport_CachedLocalURL(url, YES);
    return SpliceKitURLImportPrepareLocalURLs(@[url], outError)[url] ?: url;
}

