#import "SpliceKitTemplateCache.h"
#import <CoreServices/CoreServices.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

static const uint32_t sTemplateCacheMagic = 0x43544b53; // SKTC
static const uint32_t sTemplateCacheVersion = 1;
static const NSUInteger sTemplateCacheMaxBytes = 128 * 1024 * 1024;

typedef struct {
    uint32_t magic, version, identityLength, snapshotLength;
    FSEventStreamEventId since;
} SpliceKitTemplateCacheHeader;
_Static_assert(sizeof(SpliceKitTemplateCacheHeader) == 24, "template cache header layout");

NSString *SpliceKit_templateCacheDirectory(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/SpliceKit/template-index"];
}

static uint64_t SpliceKit_templateChecksum(const void *bytes, size_t length) {
    const uint8_t *p = bytes;
    uint64_t hash = 14695981039346656037ULL;
    for (size_t i = 0; i < length; ++i) hash = (hash ^ p[i]) * 1099511628211ULL;
    return hash;
}

static NSData *SpliceKit_cacheIdentity(NSString *path, NSString *realPath, NSString *volumeUUID,
                                     NSString *eventsUUID, ino_t inode) {
    char build[128] = {0};
    size_t size = sizeof(build);
    if (sysctlbyname("kern.osversion", build, &size, NULL, 0) || !size || !build[0]) return nil;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    id appExtensions = [defaults objectForKey:@"AppleShowAllExtensions"];
    id globalExtensions = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("AppleShowAllExtensions"),
                                                                     kCFPreferencesAnyApplication));
    id finderExtensions = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("AppleShowAllExtensions"),
                                                                     CFSTR("com.apple.finder")));
    NSArray *identity = @[path, realPath, volumeUUID, eventsUUID, @(inode), @(build),
        NSLocale.preferredLanguages, NSLocale.currentLocale.localeIdentifier,
        [defaults objectForKey:@"AppleLanguages"] ?: NSNull.null,
        appExtensions ?: NSNull.null, globalExtensions ?: NSNull.null, finderExtensions ?: NSNull.null];
    return [NSJSONSerialization isValidJSONObject:identity] ?
        [NSJSONSerialization dataWithJSONObject:identity options:NSJSONWritingSortedKeys error:NULL] : nil;
}

static const char *SpliceKit_relativeToMount(const char *path, const char *mount) {
    size_t length = strlen(mount);
    if (!length || strncmp(path, mount, length)) return NULL;
    if (length == 1) return path + 1;
    if (path[length] == '/') return path + length + 1;
    return path[length] ? NULL : path + length;
}

static BOOL SpliceKit_mountsInsideTemplateRoot(const char *resolved, const char *physical) {
    struct statfs *mounts = NULL;
    int count = getmntinfo_r_np(&mounts, MNT_NOWAIT);
    BOOL ambiguous = count <= 0;
    for (int i = 0; i < count && !ambiguous; ++i) {
        const char *mount = mounts[i].f_mntonname;
        const char *one = SpliceKit_relativeToMount(mount, resolved);
        const char *two = SpliceKit_relativeToMount(mount, physical);
        ambiguous = (one && *one) || (two && *two);
    }
    free(mounts);
    return ambiguous;
}

typedef struct {
    dispatch_semaphore_t progress;
    atomic_uint flags;
    atomic_bool changed;
    _Atomic(FSEventStreamEventId) latest;
} SpliceKitHistoryState;

static const FSEventStreamEventFlags sUnreliableHistory = kFSEventStreamEventFlagMustScanSubDirs |
    kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
    kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged |
    kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount;

static void SpliceKit_templateHistoryCallback(ConstFSEventStreamRef stream, void *context, size_t count,
    void *paths, const FSEventStreamEventFlags flags[], const FSEventStreamEventId ids[]) {
    (void)paths;
    (void)ids;
    SpliceKitHistoryState *state = context;
    FSEventStreamEventFlags combined = 0;
    BOOL changed = NO;
    for (size_t i = 0; i < count; ++i) {
        combined |= flags[i];
        // The per-device stream already scopes ordinary events to the requested root.
        changed |= flags[i] != kFSEventStreamEventFlagHistoryDone;
    }
    if (changed) atomic_store(&state->changed, true);
    atomic_store(&state->latest, FSEventStreamGetLatestEventId(stream));
    atomic_fetch_or(&state->flags, combined);
    dispatch_semaphore_signal(state->progress);
}

static FSEventStreamEventId SpliceKit_queryTemplateHistory(dev_t device, NSString *relative,
    FSEventStreamEventId since, dispatch_time_t deadline, BOOL *changed, NSString **reason) {
    SpliceKitHistoryState state = { .progress = dispatch_semaphore_create(0) };
    atomic_init(&state.flags, 0);
    atomic_init(&state.changed, false);
    atomic_init(&state.latest, since);
    FSEventStreamContext context = { 0, &state, NULL, NULL, NULL };
    FSEventStreamRef stream = FSEventStreamCreateRelativeToDevice(NULL, SpliceKit_templateHistoryCallback,
        &context, device, (__bridge CFArrayRef)@[relative], since, 0.01,
        kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot);
    if (!stream) {
        *reason = @"FSEvents stream unavailable";
        return 0;
    }
    dispatch_queue_t callbackQueue = dispatch_queue_create("com.splicekit.template-history", DISPATCH_QUEUE_SERIAL);
    FSEventStreamSetDispatchQueue(stream, callbackQueue);
    BOOL started = FSEventStreamStart(stream), complete = started;
    if (started) {
        while (!(atomic_load(&state.flags) & kFSEventStreamEventFlagHistoryDone)) {
            if (dispatch_semaphore_wait(state.progress, deadline)) { complete = NO; break; }
        }
        if (complete) {
            // Include events already queued when the historical marker was delivered.
            FSEventStreamEventId fence = FSEventStreamFlushAsync(stream);
            while (atomic_load(&state.latest) < fence) {
                if (dispatch_semaphore_wait(state.progress, deadline)) { complete = NO; break; }
            }
        }
        FSEventStreamStop(stream);
    }
    FSEventStreamInvalidate(stream);
    FSEventStreamRelease(stream);
    dispatch_sync(callbackQueue, ^{});
    if (!started || !complete || (atomic_load(&state.flags) & sUnreliableHistory)) {
        *reason = !started ? @"FSEvents start failed" : !complete ? @"FSEvents timeout" : @"FSEvents history incomplete";
        return 0;
    }
    *changed = atomic_load(&state.changed);
    FSEventStreamEventId latest = atomic_load(&state.latest);
    if (latest < since || latest == kFSEventStreamEventIdSinceNow) {
        *reason = @"invalid FSEvents watermark";
        return 0;
    }
    return latest;
}

static FSEventStreamEventId SpliceKit_templateHistory(dev_t device, NSString *relative,
    FSEventStreamEventId since, BOOL *changed, NSString **reason) {
    if (!since || since == kFSEventStreamEventIdSinceNow) {
        if (reason) *reason = @"FSEvents watermark unavailable";
        return 0;
    }
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC);
    dispatch_group_t job = dispatch_group_create();
    __block FSEventStreamEventId latest = 0;
    __block BOOL didChange = NO;
    __block NSString *failure = nil;
    dispatch_group_async(job, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSString *problem = nil;
            latest = SpliceKit_queryTemplateHistory(device, relative, since, deadline, &didChange, &problem);
            failure = problem;
        }
    });
    if (dispatch_group_wait(job, deadline)) {
        if (reason) *reason = @"FSEvents timeout";
        return 0;
    }
    if (reason) *reason = failure;
    if (changed) *changed = didChange;
    return latest;
}

@implementation SpliceKitTemplateCache {
    NSString *_path, *_directory, *_relative;
    NSData *_identity;
    dev_t _device;
    FSEventStreamEventId _beforeWalk, _readWatermark;
    BOOL _readHistoryAttempted;
}

- (instancetype)initWithPath:(NSString *)path directory:(NSString *)directory reason:(NSString **)reason {
    if (!(self = [super init])) return nil;
    char resolved[PATH_MAX], physical[PATH_MAX];
    const char *fsPath = path.fileSystemRepresentation;
    if (!fsPath || !realpath(fsPath, resolved)) {
        if (reason) *reason = @"template root unavailable";
        return nil;
    }
    struct stat statInfo;
    struct statfs mount;
    int fd = open(resolved, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    BOOL available = fd >= 0 && !fstat(fd, &statInfo) && !fstatfs(fd, &mount) && !faccessat(fd, ".", X_OK, AT_EACCESS);
    if (available && fcntl(fd, F_GETPATH_NOFIRMLINK, physical)) strlcpy(physical, resolved, sizeof(physical));
    if (fd >= 0) close(fd);
    if (!available || !(mount.f_flags & MNT_LOCAL)) {
        if (reason) *reason = @"template volume unavailable or not local";
        return nil;
    }
    // APFS firmlinks may hide the actual data-volume mount prefix. For external
    // volumes realpath already supplies the correct prefix, unlike F_GETPATH_NOFIRMLINK.
    const char *relative = SpliceKit_relativeToMount(resolved, mount.f_mntonname) ?:
                           SpliceKit_relativeToMount(physical, mount.f_mntonname);
    if (!relative || SpliceKit_mountsInsideTemplateRoot(resolved, physical)) {
        if (reason) *reason = @"template root has ambiguous volume boundaries";
        return nil;
    }
    NSString *realPath = @(resolved), *relativePath = @(relative), *volumeUUID = nil;
    if (!realPath || !relativePath) {
        if (reason) *reason = @"template path encoding unavailable";
        return nil;
    }
    NSURL *url = [NSURL fileURLWithPath:realPath isDirectory:YES];
    if (![url getResourceValue:&volumeUUID forKey:NSURLVolumeUUIDStringKey error:NULL] || !volumeUUID.length) {
        if (reason) *reason = @"volume UUID unavailable";
        return nil;
    }
    CFUUIDRef uuid = FSEventsCopyUUIDForDevice(statInfo.st_dev);
    if (!uuid) {
        if (reason) *reason = @"FSEvents database UUID unavailable";
        return nil;
    }
    NSString *eventsUUID = CFBridgingRelease(CFUUIDCreateString(NULL, uuid));
    CFRelease(uuid);
    NSData *identity = SpliceKit_cacheIdentity(path, realPath, volumeUUID, eventsUUID, statInfo.st_ino);
    if (!identity) {
        if (reason) *reason = @"template cache identity unavailable";
        return nil;
    }
    _path = [path copy];
    _directory = [directory copy];
    _relative = relativePath;
    _identity = identity;
    _device = statInfo.st_dev;
    const char *key = path.UTF8String;
    uint64_t hash = SpliceKit_templateChecksum(key, strlen(key));
    _filePath = [_directory stringByAppendingPathComponent:[NSString stringWithFormat:@"%016llx.idx", hash]];
    return self;
}

- (BOOL)captureBeforeWalkWithReason:(NSString **)reason {
    // A completed read already sampled before the walk; do not wait another second
    // for the same journal when that read timed out or reported an unreliable history.
    if (_readHistoryAttempted) {
        _beforeWalk = _readWatermark;
        return _beforeWalk != 0;
    }
    // The date API gives a conservative journal starting point, not the exact latest
    // per-device ID. HistoryDone advances it without borrowing the host-wide ID.
    FSEventStreamEventId seed = FSEventsGetLastEventIdForDeviceBeforeTime(_device, (CFAbsoluteTime)time(NULL));
    _beforeWalk = SpliceKit_templateHistory(_device, _relative, seed, NULL, reason);
    return _beforeWalk != 0;
}

- (SpliceKitTemplateIndex *)readWithReason:(NSString **)reason historyMilliseconds:(double *)historyMilliseconds {
    if (historyMilliseconds) *historyMilliseconds = 0;
    struct stat info;
    if (stat(_filePath.fileSystemRepresentation, &info) || !S_ISREG(info.st_mode)) {
        if (reason) *reason = @"no template cache";
        return nil;
    }
    SpliceKitTemplateCacheHeader header;
    size_t minimum = sizeof(header) + sizeof(uint64_t);
    NSData *data = info.st_size >= (off_t)minimum && info.st_size <= (off_t)sTemplateCacheMaxBytes ?
        [NSData dataWithContentsOfFile:_filePath] : nil;
    if (data.length < minimum || data.length > sTemplateCacheMaxBytes) {
        if (reason) *reason = @"template cache length invalid";
        return nil;
    }
    const char *bytes = data.bytes;
    memcpy(&header, bytes, sizeof(header));
    if (header.magic != sTemplateCacheMagic || header.version != sTemplateCacheVersion) {
        if (reason) *reason = @"template cache version incompatible";
        return nil;
    }
    if ((uint64_t)header.identityLength + header.snapshotLength != data.length - minimum) {
        if (reason) *reason = @"template cache length invalid";
        return nil;
    }
    uint64_t checksum;
    memcpy(&checksum, bytes + data.length - sizeof(checksum), sizeof(checksum));
    if (checksum != SpliceKit_templateChecksum(bytes, data.length - sizeof(checksum))) {
        if (reason) *reason = @"template cache checksum mismatch";
        return nil;
    }
    if (header.identityLength != _identity.length || memcmp(bytes + sizeof(header), _identity.bytes, _identity.length)) {
        if (reason) *reason = @"template cache identity changed";
        return nil;
    }
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    BOOL changed = NO;
    _readHistoryAttempted = YES;
    _readWatermark = 0;
    FSEventStreamEventId latest = SpliceKit_templateHistory(_device, _relative, header.since, &changed, reason);
    if (historyMilliseconds) *historyMilliseconds = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e6;
    if (!latest) return nil;
    // A journal replacement during the validation window must not inherit the old verdict.
    SpliceKitTemplateCache *now = [[SpliceKitTemplateCache alloc] initWithPath:_path directory:_directory reason:NULL];
    if (!now || ![_identity isEqualToData:now->_identity]) {
        if (reason) *reason = @"template cache identity changed during history";
        return nil;
    }
    _readWatermark = latest;
    if (changed) {
        if (reason) *reason = @"FSEvents reported a template root change";
        return nil;
    }
    NSRange snapshot = NSMakeRange(sizeof(header) + header.identityLength, header.snapshotLength);
    SpliceKitTemplateIndex *index = [SpliceKitTemplateIndex indexAtPath:_path fromData:data range:snapshot];
    if (reason) *reason = index ? @"clean FSEvents history" : @"template cache snapshot invalid";
    return index;
}

- (dispatch_group_t)saveIndex:(SpliceKitTemplateIndex *)index {
    dispatch_group_t work = dispatch_group_create();
    FSEventStreamEventId since = _beforeWalk;
    if (!since) return work;
    static dispatch_queue_t writer;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        writer = dispatch_queue_create("com.splicekit.template-cache-write",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    dispatch_group_async(work, writer, ^{
        @autoreleasepool {
            SpliceKitTemplateCache *now = [[SpliceKitTemplateCache alloc] initWithPath:self->_path
                                                                            directory:self->_directory reason:NULL];
            if (!now || ![self->_identity isEqualToData:now->_identity]) return;
            SpliceKitTemplateCacheHeader header = { sTemplateCacheMagic, sTemplateCacheVersion,
                                                    (uint32_t)self->_identity.length, 0, since };
            NSMutableData *data = [NSMutableData dataWithCapacity:index.entryCount * 64];
            [data appendBytes:&header length:sizeof(header)];
            [data appendData:self->_identity];
            NSUInteger offset = data.length;
            if (![index appendSnapshotToData:data] || data.length > sTemplateCacheMaxBytes - sizeof(uint64_t)) return;
            header.snapshotLength = (uint32_t)(data.length - offset);
            memcpy(data.mutableBytes, &header, sizeof(header));
            uint64_t checksum = SpliceKit_templateChecksum(data.bytes, data.length);
            [data appendBytes:&checksum length:sizeof(checksum)];
            if ([NSFileManager.defaultManager createDirectoryAtPath:self->_directory withIntermediateDirectories:YES
                                                        attributes:nil error:NULL]) {
                [data writeToFile:self->_filePath options:NSDataWritingAtomic error:NULL];
            }
        }
    });
    return work;
}
@end

@implementation SpliceKitTemplatePrefetch {
    dispatch_group_t _work;
    SpliceKitTemplateIndex *_index;
    NSString *_reason;
    BOOL _cached;
}

+ (instancetype)startAtPath:(NSString *)path cacheDirectory:(NSString *)directory allowCached:(BOOL)allowCached {
    SpliceKitTemplatePrefetch *prefetch = [self new];
    prefetch->_work = dispatch_group_create();
    NSString *root = [path copy], *cacheDirectory = [directory copy];
    dispatch_group_async(prefetch->_work, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSString *reason = nil, *walkFailure = nil;
            SpliceKitTemplateCache *cache = cacheDirectory ? [[SpliceKitTemplateCache alloc]
                initWithPath:root directory:cacheDirectory reason:&reason] : nil;
            if (!cacheDirectory) reason = @"root has no native rescan";
            if (cache && allowCached) prefetch->_index = [cache readWithReason:&reason historyMilliseconds:NULL];
            prefetch->_cached = prefetch->_index != nil;
            if (!prefetch->_cached) {
                NSString *watermarkFailure = nil;
                BOOL canSave = [cache captureBeforeWalkWithReason:&watermarkFailure];
                prefetch->_index = [SpliceKitTemplateIndex buildAtPath:root reason:&walkFailure];
                if (prefetch->_index && canSave) [cache saveIndex:prefetch->_index];
                if (cache && !allowCached) reason = @"fresh rescan";
                if (watermarkFailure) reason = [NSString stringWithFormat:@"%@; %@", reason ?: @"walked", watermarkFailure];
            }
            prefetch->_reason = walkFailure ?: reason;
        }
    });
    return prefetch;
}

- (SpliceKitTemplateIndex *)awaitWithReason:(NSString **)reason cached:(BOOL *)cached {
    dispatch_group_wait(_work, DISPATCH_TIME_FOREVER);
    if (reason) *reason = _reason;
    if (cached) *cached = _cached;
    return _index;
}
@end
