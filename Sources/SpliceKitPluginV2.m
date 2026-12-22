#import "SpliceKitPluginV2.h"
#import "SpliceKitPluginRegistry.h"
#import "SpliceKitPlugins.h"
#import "SpliceKit.h"
#import "SpliceKitSentry.h"
#import <CommonCrypto/CommonDigest.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <mach-o/loader.h>
#import <mach-o/fat.h>
#import <sys/mman.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <unistd.h>
#import <libkern/OSByteOrder.h>
#import <math.h>
#import <poll.h>

extern NSDictionary *SpliceKit_handleRequest(NSDictionary *request);
extern void SpliceKit_scheduleRPCOnMain(dispatch_block_t block);

NSString * const SpliceKitPluginErrorDomainV2 = @"SpliceKit.PluginV2";
static const NSUInteger kMaxBytes = 1024 * 1024;
static const NSUInteger kMaxFrames = 256;
static const NSUInteger kMaxRequestBytes = 64 * 1024 * 1024;
static NSLock *sLock;
static NSMutableArray *sImages;
static NSMutableDictionary *sMethods;
static NSMutableSet *sLegacyNames;
static NSMutableDictionary<NSString *, NSObject *> *sLegacyRevisions;
static NSMutableSet *sLuaIds;
static NSMutableSet *sConnections;
static NSString *sGeneration;
static BOOL sLoading;
static BOOL sStopping;

@interface SpliceKitPluginOwnerV2 : NSObject
@property(nonatomic, copy) NSString *ownerId;
@property(nonatomic, copy) NSString *pluginId;
@property(nonatomic, copy) NSString *dataPath;
@property(nonatomic, copy) NSDictionary *image;
@property(nonatomic, copy) NSDictionary *provider;
@property(nonatomic) void *handle;
@property(nonatomic) BOOL installing;
@property(nonatomic) BOOL installed;
@property(nonatomic, copy) void (^closedHandler)(NSDictionary *);
@end
@implementation SpliceKitPluginOwnerV2
@end

@interface SpliceKitFrameV2 : NSObject
@property(nonatomic, strong) NSData *bytes;
@property(nonatomic) NSUInteger offset;
@property(nonatomic, copy) NSString *subscriptionId;
@end
@implementation SpliceKitFrameV2
@end

@interface SpliceKitConnectionV2 : NSObject
@property(nonatomic) int writerFd;
@property(nonatomic) BOOL live;
@property(nonatomic, copy) NSString *connectionId;
@property(nonatomic, copy) NSString *generation;
@property(nonatomic, strong) dispatch_queue_t ioQueue;
@property(nonatomic, strong) dispatch_source_t writer;
@property(nonatomic, strong) dispatch_source_t monitor;
@property(nonatomic) BOOL writerResumed;
@property(nonatomic) BOOL monitorResumed;
@property(nonatomic, strong) NSMutableArray<SpliceKitFrameV2 *> *frames;
@property(nonatomic) NSUInteger queuedBytes;
// Set while the reader waits for the queue to have room, or to become empty.
@property(nonatomic, strong) dispatch_semaphore_t queueWaiter;
@property(nonatomic) BOOL waiterNeedsEmpty;
// The reader may hold input it has not answered yet.
@property(nonatomic) BOOL answering;
@property(nonatomic, copy) NSArray<NSString *> *patterns;
@property(nonatomic, copy) NSString *subscriptionId;
@property(nonatomic, strong) NSMutableSet<SpliceKitPluginOwnerV2 *> *owners;
@property(nonatomic, strong) NSHashTable<SpliceKitRequestContextV2 *> *contexts;
@end
@implementation SpliceKitConnectionV2
@end

@interface SpliceKitRequestContextV2 : NSObject
@property(nonatomic, strong) SpliceKitPluginOwnerV2 *owner;
@property(nonatomic, strong) SpliceKitConnectionV2 *connection;
@property(nonatomic, copy) NSString *requestId;
@property(nonatomic) BOOL revoked;
@property(nonatomic) BOOL admitted;
@property(nonatomic) BOOL finished;
@end
@implementation SpliceKitRequestContextV2
@end

static void State(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sLock = [NSLock new];
        sImages = [NSMutableArray new];
        sMethods = [NSMutableDictionary new];
        sLegacyNames = [NSMutableSet new];
        sLegacyRevisions = [NSMutableDictionary new];
        sLuaIds = [NSMutableSet new];
        sConnections = [NSMutableSet new];
        sGeneration = NSUUID.UUID.UUIDString;
    });
}

static BOOL Fail(NSError **error, SpliceKitPluginErrorV2 code, NSString *message) {
    if (error) *error = [NSError errorWithDomain:SpliceKitPluginErrorDomainV2 code:code
                                      userInfo:@{NSLocalizedDescriptionKey: message}];
    return NO;
}
static void Clear(NSError **error) { if (error) *error = nil; }
NSDictionary *SpliceKitV2RPCError(NSError *error) {
    return @{@"error": @{@"code": @(-32000), @"message": error.localizedDescription ?: @"SDK v2 error",
        @"data": @{@"domain": error.domain ?: SpliceKitPluginErrorDomainV2, @"code": @(error.code)}}};
}
static BOOL String(id value) { return [value isKindOfClass:NSString.class] && [value length] > 0; }

static BOOL SliceUUID(const uint8_t *bytes, size_t length, NSMutableArray *uuids) {
    if (length < sizeof(struct mach_header_64)) return NO;
    const struct mach_header_64 *header = (const void *)bytes;
    if (header->magic != MH_MAGIC_64 ||
        (header->filetype != MH_DYLIB && header->filetype != MH_BUNDLE)) return NO;
    size_t offset = sizeof(*header), end = offset + (size_t)header->sizeofcmds;
    if (end > length) return NO;
    BOOL found = NO;
    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (offset > end || end - offset < sizeof(struct load_command)) return NO;
        const struct load_command *cmd = (const void *)(bytes + offset);
        if (cmd->cmdsize < sizeof(*cmd) || cmd->cmdsize > end - offset) return NO;
        if (cmd->cmd == LC_UUID) {
            if (cmd->cmdsize != sizeof(struct uuid_command) || found) return NO;
            NSUUID *uuid = [[NSUUID alloc] initWithUUIDBytes:((const struct uuid_command *)cmd)->uuid];
            [uuids addObject:uuid.UUIDString];
            found = YES;
        }
        offset += cmd->cmdsize;
    }
    return found && offset == end;
}

static NSDictionary *Image(NSString *path, int *heldFd, NSError **error) {
    if (!String(path) || !path.isAbsolutePath) {
        Fail(error, SpliceKitPluginInvalidArgumentV2, @"absolute image path required"); return nil;
    }
    char resolved[PATH_MAX];
    if (!realpath(path.fileSystemRepresentation, resolved)) {
        Fail(error, SpliceKitPluginImageErrorV2, @"cannot resolve image"); return nil;
    }
    int fd = open(resolved, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    struct stat before, after;
    if (fd < 0 || fstat(fd, &before) || !S_ISREG(before.st_mode) || before.st_size <= 0 ||
        (uint64_t)before.st_size > SIZE_MAX) {
        if (fd >= 0) close(fd);
        Fail(error, SpliceKitPluginImageErrorV2, @"regular image required"); return nil;
    }
    size_t length = (size_t)before.st_size;
    const uint8_t *bytes = mmap(NULL, length, PROT_READ, MAP_PRIVATE, fd, 0);
    if (bytes == MAP_FAILED) { close(fd); Fail(error, SpliceKitPluginImageErrorV2, @"cannot map image"); return nil; }
    CC_SHA256_CTX sha;
    CC_SHA256_Init(&sha);
    for (size_t offset = 0; offset < length;) {
        CC_LONG count = (CC_LONG)MIN((size_t)1024 * 1024, length - offset);
        CC_SHA256_Update(&sha, bytes + offset, count); offset += count;
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &sha);
    char hex[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    for (size_t i = 0; i < sizeof(digest); i++) snprintf(hex + i * 2, 3, "%02x", digest[i]);
    NSMutableArray *uuids = [NSMutableArray new];
    BOOL valid = NO;
    uint32_t magic = 0;
    if (length >= sizeof(magic)) memcpy(&magic, bytes, sizeof(magic));
    if (magic == FAT_CIGAM || magic == FAT_CIGAM_64) {
        const struct fat_header *fat = (const void *)bytes;
        uint32_t count = OSSwapBigToHostInt32(fat->nfat_arch);
        size_t stride = magic == FAT_CIGAM ? sizeof(struct fat_arch) : sizeof(struct fat_arch_64);
        valid = count > 0 && count <= (length - sizeof(*fat)) / stride;
        for (uint32_t i = 0; valid && i < count; i++) {
            const void *entry = bytes + sizeof(*fat) + i * stride;
            uint64_t start, size;
            if (magic == FAT_CIGAM) {
                start = OSSwapBigToHostInt32(((const struct fat_arch *)entry)->offset);
                size = OSSwapBigToHostInt32(((const struct fat_arch *)entry)->size);
            } else {
                start = OSSwapBigToHostInt64(((const struct fat_arch_64 *)entry)->offset);
                size = OSSwapBigToHostInt64(((const struct fat_arch_64 *)entry)->size);
            }
            valid = start <= length && size <= length - start && SliceUUID(bytes + start, (size_t)size, uuids);
        }
    } else valid = SliceUUID(bytes, length, uuids);
    munmap((void *)bytes, length);
    BOOL stable = !fstat(fd, &after) && before.st_dev == after.st_dev && before.st_ino == after.st_ino &&
        before.st_size == after.st_size && before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec &&
        before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
        before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec && before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec;
    if (!valid || !stable) {
        close(fd); Fail(error, SpliceKitPluginImageErrorV2, @"unstable or unsupported Mach-O image"); return nil;
    }
    NSDictionary *identity = @{@"path": @(resolved), @"sha256": @(hex),
        @"device": [NSString stringWithFormat:@"%llu", (unsigned long long)before.st_dev],
        @"inode": [NSString stringWithFormat:@"%llu", (unsigned long long)before.st_ino],
        @"uuids": [uuids sortedArrayUsingSelector:@selector(compare:)]};
    if (heldFd) *heldFd = fd; else close(fd);
    return identity;
}

static BOOL SameImage(NSDictionary *a, NSDictionary *b) {
    if ([a[@"path"] isEqual:b[@"path"]] || [a[@"sha256"] isEqual:b[@"sha256"]] ||
        ([a[@"device"] isEqual:b[@"device"]] && [a[@"inode"] isEqual:b[@"inode"]])) return YES;
    for (NSString *uuid in a[@"uuids"]) if ([b[@"uuids"] containsObject:uuid]) return YES;
    return NO;
}

static NSMutableDictionary *Reserve(NSDictionary *identity, NSString *pluginId, BOOL pinned, NSError **error) {
    State(); [sLock lock];
    if (sStopping) { [sLock unlock]; Fail(error, SpliceKitPluginClosedV2, @"runtime stopped"); return nil; }
    if (pluginId && [sLuaIds containsObject:pluginId]) {
        [sLock unlock]; Fail(error, SpliceKitPluginDuplicateV2, @"plugin ID belongs to a Lua loader"); return nil;
    }
    for (NSDictionary *record in sImages) {
        if (SameImage(identity, record[@"image"]) || (pluginId && [record[@"pluginId"] isEqual:pluginId])) {
            [sLock unlock]; Fail(error, SpliceKitPluginDuplicateV2, @"image or plugin ID already reserved"); return nil;
        }
    }
    if (sLoading) { [sLock unlock]; Fail(error, SpliceKitPluginBusyV2, @"SDK loader busy"); return nil; }
    sLoading = YES;
    NSMutableDictionary *record = [@{@"image": identity, @"pluginId": pluginId ?: @"",
        @"pinned": @(pinned), @"state": @"loading"} mutableCopy];
    [sImages addObject:record];
    [sLock unlock]; return record;
}

static BOOL OwnerValid(SpliceKitPluginOwnerV2 *owner, BOOL duringInit) {
    if (![owner isKindOfClass:SpliceKitPluginOwnerV2.class]) return NO;
    for (NSDictionary *record in sImages) {
        if (record[@"owner"] == owner) return owner.installed || (duringInit && owner.installing);
    }
    return NO;
}

static NSDictionary *Capabilities(SpliceKitPluginOwnerV2 *owner) {
    return @{@"abiVersion": @2, @"structSize": @(sizeof(SpliceKitPluginHostV2)),
        @"runtimeGeneration": sGeneration, @"ownerId": owner.ownerId,
        @"imageIdentity": owner.image, @"providerImageIdentity": owner.provider,
        @"pinPolicy": @"processLifetime", @"loaderGuardPolicy": @"allSdkLoaderAliases",
        @"requestContextVersion": @2, @"eventDelivery": @"connectionBoundQueue",
        @"subscriptionBarrier": @"ackFrameEnqueuedBeforeActivation",
        @"disconnectInvalidation": @"beforeCallback"};
}
static NSDictionary *CopyCapabilities(SpliceKitPluginOwnerV2 *owner, NSError **error) NS_RETURNS_RETAINED;
static NSDictionary *CopyCapabilities(SpliceKitPluginOwnerV2 *owner, NSError **error) {
    State(); Clear(error); [sLock lock];
    NSDictionary *result = OwnerValid(owner, NO) ? Capabilities(owner) : nil;
    [sLock unlock];
    if (!result) Fail(error, SpliceKitPluginNotInstalledV2, @"owner not installed");
    return result;
}
static BOOL RegisterMethod(SpliceKitPluginOwnerV2 *owner, NSString *method,
                           SpliceKitRequestHandlerV2 handler, NSDictionary *metadata, NSError **error) {
    State(); Clear(error);
    if (!String(method) || !handler || ![metadata isKindOfClass:NSDictionary.class])
        return Fail(error, SpliceKitPluginInvalidArgumentV2, @"method, handler and metadata required");
    // Built-in namespaces are reserved even where the metadata catalog is incomplete.
    NSString *prefix = [method componentsSeparatedByString:@"."].firstObject;
    static NSSet *reserved;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        reserved = [NSSet setWithArray:@[@"system", @"runtime", @"object", @"timeline", @"spine", @"playback",
            @"fcpxml", @"otio", @"effects", @"transcript", @"captions", @"transitions", @"command",
            @"liveCam", @"immersivePreview", @"dualTimeline", @"browser", @"braw", @"menu", @"inspector",
            @"view", @"roles", @"mixer", @"audioBusDiagnostics", @"share", @"project", @"urlImport",
            @"tool", @"dialog", @"viewer", @"backgroundRender", @"options", @"beats", @"flexmusic",
            @"montage", @"sections", @"structure", @"debug", @"lua", @"plugin", @"events", @"async", @"bridge", @"scene"]];
    });
    BOOL builtin = [reserved containsObject:prefix] || SpliceKit_builtinMetadataForMethod(method) != nil;
    [sLock lock];
    BOOL ok = OwnerValid(owner, YES);
    if (!ok) Fail(error, SpliceKitPluginInvalidOwnerV2, @"invalid owner");
    else if (builtin || sMethods[method] || [sLegacyNames containsObject:method])
        ok = Fail(error, SpliceKitPluginMethodConflictV2, @"method already registered or reserved");
    else sMethods[method] = @{@"owner": owner, @"handler": [handler copy], @"metadata": [metadata copy]};
    [sLock unlock]; return ok;
}
static NSDictionary *CopyIdentity(SpliceKitPluginOwnerV2 *, SpliceKitRequestContextV2 *, NSError **) NS_RETURNS_RETAINED;
static SpliceKitEventEnqueueResultV2 EnqueueEvent(SpliceKitPluginOwnerV2 *, SpliceKitRequestContextV2 *, NSString *, NSDictionary *, NSError **);
static BOOL SetClosed(SpliceKitPluginOwnerV2 *owner, void (^handler)(NSDictionary *), NSError **error) {
    State(); Clear(error); [sLock lock];
    BOOL ok = OwnerValid(owner, YES) && owner.installing && handler && !owner.closedHandler;
    if (ok) owner.closedHandler = handler;
    else Fail(error, SpliceKitPluginInvalidOwnerV2, @"close handler must be set once during init");
    [sLock unlock]; return ok;
}
static const SpliceKitPluginHostV2 sHost = {
    2, sizeof(SpliceKitPluginHostV2), CopyCapabilities, RegisterMethod, CopyIdentity, EnqueueEvent, SetClosed
};
static void PluginLog(NSString *format, ...) NS_FORMAT_FUNCTION(1,2);
static void PluginLog(NSString *format, ...) {
    va_list args; va_start(args, format);
    NSString *text = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args); SpliceKit_log(@"%@", text);
}
static SpliceKitPluginAPI LegacyAPI(SpliceKitPluginOwnerV2 *owner) {
    return (SpliceKitPluginAPI){1, owner.pluginId.UTF8String, owner.dataPath.UTF8String,
        SpliceKit_registerPluginMethod, SpliceKit_unregisterPluginMethod, PluginLog,
        SpliceKitPlugins_executeOnMainThread, SpliceKit_executeOnMainThreadAsync, SpliceKit_broadcastEvent,
        SpliceKit_storeHandle, SpliceKit_resolveHandle, SpliceKit_releaseHandle,
        SpliceKit_swizzleMethod, SpliceKit_unswizzleMethod, SpliceKit_handleRequest};
}

NSDictionary *SpliceKitPluginInstallPinnedV2(NSString *path, NSString *pluginId, NSString *dataPath, NSError **error) {
    Clear(error); State();
    if (!String(pluginId) || !String(dataPath) || !dataPath.isAbsolutePath) {
        Fail(error, SpliceKitPluginInvalidArgumentV2, @"pluginId and absolute dataPath required"); return nil;
    }
    int fd = -1;
    NSDictionary *identity = Image(path, &fd, error);
    if (!identity) return nil;
    NSMutableDictionary *record = Reserve(identity, pluginId, YES, error);
    if (!record) { close(fd); return nil; }
    SpliceKitPluginOwnerV2 *owner = [SpliceKitPluginOwnerV2 new];
    owner.pluginId = pluginId; owner.dataPath = dataPath; owner.ownerId = NSUUID.UUID.UUIDString;
    owner.image = identity; owner.installing = YES;
    [sLock lock]; record[@"owner"] = owner; [sLock unlock];
    BOOL ok = NO;
    @try {
        Dl_info providerInfo;
        if (!dladdr((const void *)&SpliceKitPluginInstallPinnedV2, &providerInfo)) {
            Fail(error, SpliceKitPluginImageErrorV2, @"SDK provider image missing");
        } else {
            NSDictionary *provider = Image(@(providerInfo.dli_fname), NULL, error);
            if (provider) {
                void *providerHandle = dlopen(providerInfo.dli_fname, RTLD_NOW | RTLD_LOCAL | RTLD_NOLOAD);
                if (!providerHandle) Fail(error, SpliceKitPluginImageErrorV2, @"SDK provider handle missing");
                else {
                    owner.provider = provider;
                    [sLock lock];
                    BOOL present = NO;
                    for (NSMutableDictionary *r in sImages) if (SameImage(provider, r[@"image"])) {
                        r[@"pinned"] = @YES; present = YES;
                    }
                    if (!present) [sImages addObject:[@{@"image": provider, @"pluginId": @"", @"pinned": @YES,
                        @"state": @"provider", @"handle": [NSValue valueWithPointer:providerHandle]} mutableCopy]];
                    [sLock unlock];
                    // Even duplicate provider references intentionally remain held for process lifetime.
                    owner.handle = dlopen([identity[@"path"] fileSystemRepresentation], RTLD_NOW | RTLD_LOCAL);
                    if (!owner.handle) Fail(error, SpliceKitPluginImageErrorV2, @"dlopen failed");
                    else {
                        [sLock lock]; record[@"handle"] = [NSValue valueWithPointer:owner.handle]; [sLock unlock];
                        SpliceKitPluginInitFuncV2 entry = (SpliceKitPluginInitFuncV2)dlsym(owner.handle, "SpliceKitPlugin_initV2");
                        Dl_info actual;
                        NSDictionary *loaded = entry && dladdr((const void *)entry, &actual) ? Image(@(actual.dli_fname), NULL, error) : nil;
                        NSDictionary *after = Image(identity[@"path"], NULL, error);
                        struct stat held, current;
                        BOOL sameFile = !fstat(fd, &held) && !stat([identity[@"path"] fileSystemRepresentation], &current) &&
                            held.st_dev == current.st_dev && held.st_ino == current.st_ino;
                        if (!entry || !loaded || ![loaded isEqual:identity] || ![after isEqual:identity] || !sameFile)
                            Fail(error, SpliceKitPluginEntryErrorV2, @"entry or loaded image identity mismatch");
                        else {
                            SpliceKitPluginAPI legacy = LegacyAPI(owner);
                            NSError *initError = nil;
                            SpliceKitLegacyInitScope *scope = SpliceKit_beginLegacyPluginInit(owner);
                            @try {
                                ok = entry(&legacy, &sHost, owner, &initError);
                                if (!ok) Fail(error, SpliceKitPluginInitErrorV2, @"initV2 rejected installation");
                            } @finally {
                                SpliceKit_endLegacyPluginInit(scope, ok);
                            }
                        }
                    }
                }
            }
        }
    } @catch (NSException *exception) {
        ok = NO;
        Fail(error, SpliceKitPluginExceptionV2, @"plugin installation exception");
    } @finally {
        close(fd);
        [sLock lock]; owner.installing = NO; owner.installed = ok;
        record[@"state"] = ok ? @"installed" : @"failed";
        if (!ok) {
            for (NSString *name in [sMethods.allKeys copy])
                if (sMethods[name][@"owner"] == owner) [sMethods removeObjectForKey:name];
        }
        sLoading = NO; [sLock unlock];
    }
    if (!ok) return nil;
    Clear(error); return Capabilities(owner);
}

BOOL SpliceKitV2LoadLegacy(NSString *path, NSString *pluginId, BOOL (^initialize)(void *), NSError **error) {
    Clear(error);
    int fd = -1; NSDictionary *identity = Image(path, &fd, error);
    if (!identity) return NO;
    NSMutableDictionary *record = Reserve(identity, pluginId, NO, error);
    if (!record) { close(fd); return NO; }
    BOOL ok = NO; void *handle = NULL;
    @try {
        handle = dlopen([identity[@"path"] fileSystemRepresentation], RTLD_NOW | RTLD_LOCAL);
        NSDictionary *after = handle ? Image(identity[@"path"], NULL, error) : nil;
        if (handle && [after isEqual:identity]) ok = initialize ? initialize(handle) : YES;
        if (!ok) Fail(error, SpliceKitPluginImageErrorV2, @"legacy image initialization failed");
    } @catch (NSException *exception) { Fail(error, SpliceKitPluginExceptionV2, @"legacy image exception"); }
    @finally {
        close(fd); [sLock lock];
        if (handle) record[@"handle"] = [NSValue valueWithPointer:handle];
        record[@"state"] = ok ? @"legacy" : @"failed"; sLoading = NO; [sLock unlock];
    }
    return ok;
}

BOOL SpliceKitV2PluginIsProtected(NSString *pluginId) {
    State(); [sLock lock]; BOOL protected = NO;
    for (NSDictionary *r in sImages) if ([r[@"pluginId"] isEqual:pluginId] && [r[@"pinned"] boolValue]) protected = YES;
    [sLock unlock]; return protected;
}

NSDictionary *SpliceKitV2DebugLoad(NSDictionary *params) {
    NSString *action = params[@"action"] ?: @"load";
    if (params[@"mode"]) {
        NSSet *keys = [NSSet setWithArray:params.allKeys];
        BOOL status = [action isEqual:@"status"];
        NSSet *expected = [NSSet setWithArray:status ? @[@"action", @"mode", @"pluginId"] :
            @[@"action", @"mode", @"path", @"pluginId", @"dataPath"]];
        NSError *error = nil;
        if (![params[@"mode"] isEqual:@"pinnedV2"] || (!status && ![action isEqual:@"load"]) ||
            ![keys isEqual:expected] || !String(params[@"pluginId"])) {
            Fail(&error, SpliceKitPluginInvalidArgumentV2, @"exact pinnedV2 load or status parameters required");
            return SpliceKitV2RPCError(error);
        }
        if (status) {
            State(); [sLock lock];
            NSDictionary *receipt = nil;
            if (!sStopping) for (NSDictionary *record in sImages) {
                SpliceKitPluginOwnerV2 *owner = record[@"owner"];
                if ([record[@"pluginId"] isEqual:params[@"pluginId"]] &&
                    [record[@"state"] isEqual:@"installed"] && [record[@"pinned"] boolValue] && owner.installed) {
                    receipt = Capabilities(owner);
                    break;
                }
            }
            [sLock unlock];
            if (!receipt) Fail(&error, SpliceKitPluginNotInstalledV2, @"v2 owner not installed");
            return receipt ?: SpliceKitV2RPCError(error);
        }
        NSDictionary *receipt = SpliceKitPluginInstallPinnedV2(params[@"path"], params[@"pluginId"], params[@"dataPath"], &error);
        return receipt ?: SpliceKitV2RPCError(error);
    }
    State();
    if ([action isEqual:@"list"]) {
        [sLock lock]; NSMutableArray *paths = [NSMutableArray new];
        for (NSDictionary *r in sImages) [paths addObject:r[@"image"][@"path"]];
        [sLock unlock]; return @{@"plugins": paths, @"count": @(paths.count)};
    }
    NSString *path = params[@"path"];
    if ([action isEqual:@"load"]) {
        // NSBundle executable paths also enter the same pre-constructor registry.
        NSString *binary = path;
        if ([path hasSuffix:@".bundle"] || [path hasSuffix:@".framework"]) binary = [NSBundle bundleWithPath:path].executablePath;
        NSError *error = nil;
        return SpliceKitV2LoadLegacy(binary, nil, nil, &error) ? @{@"status": @"ok", @"path": path, @"type": @"dylib"} : SpliceKitV2RPCError(error);
    }
    NSError *error = nil;
    if ([action isEqual:@"unload"]) {
        NSDictionary *identity = Image(path, NULL, &error);
        if (!identity) return SpliceKitV2RPCError(error);
        [sLock lock]; NSMutableDictionary *target = nil;
        for (NSMutableDictionary *r in sImages) if (SameImage(identity, r[@"image"])) { target = r; break; }
        if (!target || [target[@"pinned"] boolValue] || sLoading) {
            NSInteger code = target && [target[@"pinned"] boolValue] ? SpliceKitPluginProtectedV2 : SpliceKitPluginBusyV2;
            [sLock unlock]; Fail(&error, code, @"image cannot be unloaded"); return SpliceKitV2RPCError(error);
        }
        sLoading = YES; void *handle = [target[@"handle"] pointerValue]; [sLock unlock];
        BOOL ok = handle && dlclose(handle) == 0;
        [sLock lock]; if (ok) [sImages removeObjectIdenticalTo:target]; sLoading = NO; [sLock unlock];
        if (!ok) { Fail(&error, SpliceKitPluginImageErrorV2, @"dlclose failed"); return SpliceKitV2RPCError(error); }
        return @{@"status": @"ok", @"path": path, @"type": @"dylib"};
    }
    Fail(&error, SpliceKitPluginInvalidArgumentV2, @"unknown loader action"); return SpliceKitV2RPCError(error);
}

static NSDictionary *ConnectionIdentity(SpliceKitPluginOwnerV2 *owner, SpliceKitConnectionV2 *c) {
    return @{@"runtimeGeneration": sGeneration, @"ownerId": owner.ownerId,
        @"connectionId": c.connectionId, @"connectionGeneration": c.generation};
}

static BOOL ContextLive(SpliceKitPluginOwnerV2 *owner, SpliceKitRequestContextV2 *context, NSError **error) {
    if (!OwnerValid(owner, NO)) return Fail(error, SpliceKitPluginInvalidOwnerV2, @"invalid owner");
    if (![context isKindOfClass:SpliceKitRequestContextV2.class] || context.owner != owner ||
        ![context.connection.contexts containsObject:context] || context.revoked)
        return Fail(error, SpliceKitPluginInvalidContextV2, @"invalid or revoked request context");
    if (!context.connection.live) return Fail(error, SpliceKitPluginClosedV2, @"connection closed");
    return YES;
}

static NSDictionary *CopyIdentity(SpliceKitPluginOwnerV2 *owner, SpliceKitRequestContextV2 *context, NSError **error) {
    State(); Clear(error); [sLock lock];
    NSMutableDictionary *identity = nil;
    if (ContextLive(owner, context, error)) {
        identity = [ConnectionIdentity(owner, context.connection) mutableCopy];
        identity[@"requestId"] = context.requestId;
    }
    [sLock unlock]; return [identity copy];
}

static BOOL Matches(SpliceKitConnectionV2 *c, NSString *event) {
    for (NSString *pattern in c.patterns) {
        if ([pattern isEqual:@"*"] || [pattern isEqual:event] ||
            ([pattern hasSuffix:@".*"] && [event hasPrefix:[pattern substringToIndex:pattern.length - 1]])) return YES;
    }
    return NO;
}

static NSData *Frame(NSDictionary *object) {
    if (![NSJSONSerialization isValidJSONObject:object]) return nil;
    NSMutableData *line = [[NSJSONSerialization dataWithJSONObject:object options:0 error:NULL] mutableCopy];
    [line appendBytes:"\n" length:1]; return line;
}

static BOOL Saturated(SpliceKitConnectionV2 *c) {
    return c.frames.count >= kMaxFrames || c.queuedBytes >= kMaxBytes;
}

// Call with sLock held after frames were removed or the connection closed.
static void WakeQueueWaiter(SpliceKitConnectionV2 *c) {
    if (!c.queueWaiter || (c.live && (c.waiterNeedsEmpty ? c.frames.count > 0 : Saturated(c)))) return;
    dispatch_semaphore_signal(c.queueWaiter); c.queueWaiter = nil;
}

// Only the connection's reader waits, so at most one waiter exists.
static void WaitForQueue(SpliceKitConnectionV2 *c, BOOL empty) {
    dispatch_semaphore_t waiter = nil;
    [sLock lock];
    if (c.live && (empty ? c.frames.count > 0 : Saturated(c))) {
        waiter = dispatch_semaphore_create(0);
        c.queueWaiter = waiter; c.waiterNeedsEmpty = empty;
    }
    [sLock unlock];
    if (waiter) dispatch_semaphore_wait(waiter, DISPATCH_TIME_FOREVER);
}

// sLock owns queue admission, writer source suspend state, and subscription state.
// The byte limit stops further frames. One large response or completed async
// result may exceed it, so its size alone never loses it.
static BOOL Queue(SpliceKitConnectionV2 *c, NSData *bytes, NSString *subscription) {
    if (!c.live || !bytes || Saturated(c)) return NO;
    SpliceKitFrameV2 *frame = [SpliceKitFrameV2 new];
    frame.bytes = bytes; frame.subscriptionId = subscription;
    [c.frames addObject:frame]; c.queuedBytes += bytes.length;
    if (!c.writerResumed) { c.writerResumed = YES; dispatch_resume(c.writer); }
    return YES;
}

void SpliceKitV2CloseConnection(SpliceKitConnectionV2 *c) {
    if (!c) return;
    State(); [sLock lock];
    if (!c.live) { [sLock unlock]; return; }
    c.live = NO; c.patterns = nil; c.subscriptionId = nil;
    [c.frames removeAllObjects]; c.queuedBytes = 0;
    WakeQueueWaiter(c);
    NSMutableArray *callbacks = [NSMutableArray new];
    for (SpliceKitPluginOwnerV2 *owner in c.owners) {
        if (owner.installed && owner.closedHandler)
            [callbacks addObject:@{@"handler": owner.closedHandler, @"identity": ConnectionIdentity(owner, c)}];
    }
    [c.owners removeAllObjects]; [sConnections removeObject:c];
    // shutdown revokes the socket, but only the writer cancel handler closes its
    // private descriptor, after every in-flight ioQueue callback has returned.
    shutdown(c.writerFd, SHUT_RDWR);
    if (!c.writerResumed) { c.writerResumed = YES; dispatch_resume(c.writer); }
    if (!c.monitorResumed) { c.monitorResumed = YES; dispatch_resume(c.monitor); }
    dispatch_source_cancel(c.writer); dispatch_source_cancel(c.monitor);
    [sLock unlock];
    for (NSDictionary *callback in callbacks) {
        dispatch_async(dispatch_get_main_queue(), ^{
            @try { ((void (^)(NSDictionary *))callback[@"handler"])(callback[@"identity"]); }
            @catch (NSException *exception) { SpliceKit_log(@"[PluginV2] close callback exception"); }
        });
    }
}

static void Drain(SpliceKitConnectionV2 *c) {
    BOOL broken = NO;
    [sLock lock];
    // Bound each wake so a fast peer cannot monopolize the global state lock.
    for (NSUInteger i = 0; c.live && c.frames.count && i < 16; i++) {
        SpliceKitFrameV2 *frame = c.frames.firstObject;
        ssize_t n = send(c.writerFd, (const uint8_t *)frame.bytes.bytes + frame.offset,
                         frame.bytes.length - frame.offset, MSG_DONTWAIT);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
        if (n <= 0) { broken = YES; break; }
        frame.offset += (NSUInteger)n;
        if (frame.offset == frame.bytes.length) {
            c.queuedBytes -= frame.bytes.length; [c.frames removeObjectAtIndex:0];
        }
    }
    if (c.live && !c.frames.count && c.writerResumed) {
        c.writerResumed = NO; dispatch_suspend(c.writer);
    }
    WakeQueueWaiter(c);
    [sLock unlock];
    if (broken) SpliceKitV2CloseConnection(c);
}

SpliceKitConnectionV2 *SpliceKitV2OpenConnection(int readerFd) {
    State();
    int fd = fcntl(readerFd, F_DUPFD_CLOEXEC, 0);
    if (fd < 0) return nil;
    int one = 1, flags = fcntl(fd, F_GETFL);
    // A dup shares O_NONBLOCK with the reader. Darwin can block a large send on
    // a blocking socket despite MSG_DONTWAIT, so the reader also uses readiness.
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) < 0) {
        close(fd); return nil;
    }
    SpliceKitConnectionV2 *c = [SpliceKitConnectionV2 new];
    c.writerFd = fd; c.live = YES; c.connectionId = NSUUID.UUID.UUIDString;
    c.ioQueue = dispatch_queue_create("com.splicekit.connection.v2", DISPATCH_QUEUE_SERIAL);
    c.frames = [NSMutableArray new]; c.owners = [NSMutableSet new];
    c.contexts = [NSHashTable weakObjectsHashTable];
    [sLock lock];
    static uint64_t nextGeneration = 0;
    if (sStopping || nextGeneration == UINT64_MAX) { [sLock unlock]; close(fd); return nil; }
    c.generation = [NSString stringWithFormat:@"%llu", (unsigned long long)++nextGeneration];
    c.writer = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, fd, 0, c.ioQueue);
    c.monitor = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, c.ioQueue);
    dispatch_source_set_event_handler(c.writer, ^{ Drain(c); });
    dispatch_source_set_cancel_handler(c.writer, ^{ close(fd); c.writer = nil; });
    dispatch_source_set_event_handler(c.monitor, ^{
        BOOL closed = NO;
        [sLock lock];
        if (c.live) {
            uint8_t byte;
            ssize_t n = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT);
            closed = n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR);
            // `echo … | nc` stops sending before it reads the answer. The reader
            // finds the end of input itself once the answer is out. Plugin
            // contexts must still be revoked immediately.
            if (n == 0 && (c.answering || c.frames.count) && c.owners.count == 0) closed = NO;
            // Read data is consumed only by the reader. Rearm after framing.
            if (!closed && c.monitorResumed) { c.monitorResumed = NO; dispatch_suspend(c.monitor); }
        }
        [sLock unlock];
        if (closed) SpliceKitV2CloseConnection(c);
    });
    dispatch_source_set_cancel_handler(c.monitor, ^{ c.monitor = nil; });
    [sConnections addObject:c];
    [sLock unlock]; SpliceKitV2ArmCloseMonitor(c); return c;
}

void SpliceKitV2ArmCloseMonitor(SpliceKitConnectionV2 *c) {
    State(); [sLock lock];
    if (c.live && !c.monitorResumed) { c.monitorResumed = YES; dispatch_resume(c.monitor); }
    [sLock unlock];
}
BOOL SpliceKitV2ConnectionIsLive(SpliceKitConnectionV2 *c) {
    State(); [sLock lock]; BOOL live = c.live; [sLock unlock]; return live;
}
static void SetAnswering(SpliceKitConnectionV2 *c, BOOL answering) {
    [sLock lock]; c.answering = answering; [sLock unlock];
}
void SpliceKitV2CloseAllConnections(void) {
    State(); [sLock lock]; sStopping = YES; NSArray *connections = sConnections.allObjects; [sLock unlock];
    for (SpliceKitConnectionV2 *c in connections) SpliceKitV2CloseConnection(c);
}
BOOL SpliceKitV2Reply(SpliceKitConnectionV2 *c, NSDictionary *response) {
    NSData *bytes = Frame(response);
    State(); [sLock lock]; BOOL ok = Queue(c, bytes, nil); [sLock unlock];
    if (!ok) SpliceKitV2CloseConnection(c);
    return ok;
}

// A slow client delays its own reader instead of losing the response.
static BOOL ReplyWhenReady(SpliceKitConnectionV2 *c, NSDictionary *response) {
    // A handler can return a value JSON cannot represent. Answer with an error
    // that keeps the request id, so the waiting client can match it.
    NSData *bytes = Frame(response) ?: Frame(@{@"jsonrpc": @"2.0", @"id": response[@"id"],
        @"error": @{@"code": @(-32603), @"message": @"Response serialization failed"}});
    for (;;) {
        WaitForQueue(c, NO);
        [sLock lock]; BOOL live = c.live, queued = Queue(c, bytes, nil); [sLock unlock];
        if (queued || !live) return queued;
    }
}

BOOL SpliceKitV2SubscriptionRequest(SpliceKitConnectionV2 *c, NSDictionary *request) {
    NSString *method = request[@"method"];
    if (![@[@"events.subscribe", @"events.unsubscribe", @"events.status"] containsObject:method]) return NO;
    NSDictionary *params = [request[@"params"] isKindOfClass:NSDictionary.class] ? request[@"params"] : @{};
    BOOL subscribe = [method isEqual:@"events.subscribe"], unsubscribe = [method isEqual:@"events.unsubscribe"];
    NSArray *patterns = params[@"patterns"] ?: @[@"*"];
    BOOL valid = [patterns isKindOfClass:NSArray.class] && patterns.count > 0 && patterns.count <= 256;
    if (valid) for (id pattern in patterns) if (!String(pattern)) { valid = NO; break; }
    if (subscribe && !valid) {
        SpliceKitV2Reply(c, @{@"jsonrpc": @"2.0", @"id": request[@"id"] ?: NSNull.null,
            @"error": @{@"code": @(-32602), @"message": @"nonempty string patterns required"}});
        return YES;
    }
    State(); [sLock lock];
    NSString *subscription = subscribe ? NSUUID.UUID.UUIDString : c.subscriptionId;
    NSMutableDictionary *result = [@{@"connectionId": c.connectionId,
        @"connectionGeneration": c.generation} mutableCopy];
    if (subscribe) {
        result[@"status"] = @"subscribed"; result[@"patterns"] = [[NSOrderedSet orderedSetWithArray:patterns] array];
        result[@"subscriptionId"] = subscription;
    } else if (unsubscribe) result[@"status"] = @"unsubscribed";
    else {
        result[@"subscribed"] = @(c.subscriptionId != nil);
        result[@"patterns"] = c.patterns ?: @[];
        if (subscription) result[@"subscriptionId"] = subscription;
    }
    if (subscribe || unsubscribe) {
        c.patterns = nil; c.subscriptionId = nil;
        // Keep a partially sent frame intact. Every other subscription frame is
        // still unadmitted and may be discarded before the following ACK.
        for (SpliceKitFrameV2 *frame in [c.frames copy]) {
            if (frame.subscriptionId && frame.offset == 0) {
                c.queuedBytes -= frame.bytes.length; [c.frames removeObjectIdenticalTo:frame];
            }
        }
    }
    NSData *ack = Frame(@{@"jsonrpc": @"2.0", @"id": request[@"id"] ?: NSNull.null, @"result": result});
    BOOL ok = Queue(c, ack, nil);
    if (ok && subscribe) { c.patterns = result[@"patterns"]; c.subscriptionId = subscription; }
    [sLock unlock];
    if (!ok) SpliceKitV2CloseConnection(c);
    return YES;
}

static SpliceKitEventEnqueueResultV2 EnqueueEvent(SpliceKitPluginOwnerV2 *owner,
    SpliceKitRequestContextV2 *context, NSString *name, NSDictionary *payload, NSError **error) {
    Clear(error); State();
    if (!String(name) || ![payload isKindOfClass:NSDictionary.class]) {
        Fail(error, SpliceKitPluginInvalidArgumentV2, @"event name and dictionary required");
        return SpliceKitEventInvalidContextV2;
    }
    NSData *bytes = Frame(@{@"jsonrpc": @"2.0", @"method": @"event", @"params": @{@"type": name, @"data": payload}});
    if (!bytes || bytes.length > kMaxBytes) {
        Fail(error, SpliceKitPluginInvalidArgumentV2, @"invalid or oversized event frame");
        return SpliceKitEventInvalidContextV2;
    }
    [sLock lock];
    SpliceKitEventEnqueueResultV2 result;
    NSError *validation = nil;
    if (!ContextLive(owner, context, &validation)) {
        if (error) *error = validation;
        result = validation.code == SpliceKitPluginClosedV2 ?
            SpliceKitEventConnectionClosedV2 : SpliceKitEventInvalidContextV2;
    }
    else if (!context.admitted) {
        Fail(error, SpliceKitPluginInvalidContextV2, @"request not admitted"); result = SpliceKitEventInvalidContextV2;
    } else if (!Matches(context.connection, name)) {
        Fail(error, SpliceKitPluginNotSubscribedV2, @"event not subscribed"); result = SpliceKitEventNotSubscribedV2;
    } else if (!Queue(context.connection, bytes, context.connection.subscriptionId)) {
        Fail(error, SpliceKitPluginQueueFullV2, @"connection event queue full"); result = SpliceKitEventQueueFullV2;
    } else result = SpliceKitEventEnqueuedV2;
    [sLock unlock]; return result;
}

void SpliceKitV2Broadcast(NSDictionary *event) {
    NSString *type = event[@"type"];
    if (!String(type)) return;
    NSData *bytes = Frame(@{@"jsonrpc": @"2.0", @"method": @"event", @"params": event});
    if (!bytes) return;
    State(); [sLock lock];
    for (SpliceKitConnectionV2 *c in sConnections)
        if (Matches(c, type)) Queue(c, bytes, c.subscriptionId);
    [sLock unlock];
}

BOOL SpliceKitV2HasMethod(NSString *method) {
    State(); [sLock lock]; BOOL exists = sMethods[method] != nil; [sLock unlock]; return exists;
}
BOOL SpliceKitV2MutateLegacyMethod(NSString *method,
    void (^mutation)(NSObject *, NSObject *, BOOL)) {
    State(); [sLock lock];
    @try {
        if (sMethods[method]) return NO;
        NSObject *previous = sLegacyRevisions[method];
        BOOL wasReserved = [sLegacyNames containsObject:method];
        NSObject *revision = [NSObject new];
        sLegacyRevisions[method] = revision;
        [sLegacyNames addObject:method];
        mutation(previous, revision, wasReserved);
        return YES;
    } @finally {
        [sLock unlock];
    }
}
BOOL SpliceKitV2SetLegacyMethod(NSString *method, dispatch_block_t mutation) {
    return SpliceKitV2MutateLegacyMethod(method, ^(NSObject *previous, NSObject *revision, BOOL wasReserved) {
        mutation();
    });
}
BOOL SpliceKitV2RestoreLegacyMethod(NSString *method, NSObject *revision,
    NSObject *previousRevision, BOOL wasReserved, BOOL (^restore)(void)) {
    State(); [sLock lock];
    @try {
        if (sMethods[method]) return NO;
        BOOL restored = restore();
        if (restored && sLegacyRevisions[method] == revision) {
            if (previousRevision) sLegacyRevisions[method] = previousRevision;
            else [sLegacyRevisions removeObjectForKey:method];
            if (wasReserved) [sLegacyNames addObject:method];
            else [sLegacyNames removeObject:method];
        }
        return restored;
    } @finally {
        [sLock unlock];
    }
}
NSDictionary *SpliceKitV2Metadata(void) {
    State(); [sLock lock]; NSMutableDictionary *result = [NSMutableDictionary new];
    for (NSString *name in sMethods) result[name] = sMethods[name][@"metadata"];
    [sLock unlock]; return result;
}

NSDictionary *SpliceKitV2DispatchMethod(SpliceKitConnectionV2 *c, NSString *method,
                                       NSDictionary *params, NSTimeInterval timeout, BOOL *handled) {
    State(); [sLock lock]; NSDictionary *registration = sMethods[method];
    if (handled) *handled = registration != nil;
    if (!registration) { [sLock unlock]; return nil; }
    NSError *error = nil;
    SpliceKitPluginOwnerV2 *owner = registration[@"owner"];
    if (!c.live || !OwnerValid(owner, NO) || !isfinite(timeout) || timeout <= 0) {
        [sLock unlock]; Fail(&error, SpliceKitPluginInvalidContextV2, @"live transport context required");
        return SpliceKitV2RPCError(error);
    }
    SpliceKitRequestContextV2 *context = [SpliceKitRequestContextV2 new];
    context.owner = owner; context.connection = c; context.requestId = NSUUID.UUID.UUIDString;
    [c.contexts addObject:context]; [c.owners addObject:owner];
    [sLock unlock];
    dispatch_semaphore_t completion = dispatch_semaphore_create(0);
    __block NSDictionary *result = nil;
    dispatch_block_t invoke = ^{
        @try {
            [sLock lock];
            BOOL admitted = ContextLive(owner, context, NULL);
            if (admitted) context.admitted = YES;
            [sLock unlock];
            if (!admitted) {
                NSError *failure = nil; Fail(&failure, SpliceKitPluginInvalidContextV2, @"main admission revoked");
                result = SpliceKitV2RPCError(failure);
            } else {
                SpliceKitRequestHandlerV2 handler = registration[@"handler"];
                NSDictionary *value = handler(params, context);
                if ([value isKindOfClass:NSDictionary.class]) {
                    id failure = value[@"error"];
                    result = failure ? @{@"error": [failure isKindOfClass:NSDictionary.class] ? failure :
                        @{@"code": @(-32000), @"message": [failure description]}} : @{@"result": value};
                }
                if (!result) {
                    [sLock lock]; context.revoked = YES; [sLock unlock];
                    NSError *failure = nil; Fail(&failure, SpliceKitPluginInvalidArgumentV2, @"handler must return a dictionary");
                    result = SpliceKitV2RPCError(failure);
                }
            }
        } @catch (NSException *exception) {
            [sLock lock]; context.revoked = YES; [sLock unlock];
            NSError *failure = nil; Fail(&failure, SpliceKitPluginExceptionV2, @"request handler exception");
            result = SpliceKitV2RPCError(failure);
        } @finally {
            [sLock lock]; context.finished = YES; [sLock unlock];
            dispatch_semaphore_signal(completion);
        }
    };
    if (NSThread.isMainThread) invoke();
    else {
        SpliceKit_scheduleRPCOnMain(invoke);
        int64_t nanoseconds = (int64_t)MIN(timeout * NSEC_PER_SEC, (double)INT64_MAX);
        if (dispatch_semaphore_wait(completion, dispatch_time(DISPATCH_TIME_NOW, nanoseconds)) != 0) {
            [sLock lock];
            BOOL finished = context.finished;
            if (!finished) context.revoked = YES;
            BOOL admitted = context.admitted;
            [sLock unlock];
            if (!finished) {
                Fail(&error, SpliceKitPluginTimeoutV2, admitted ? @"main timeout; mayStillExecute" : @"queued main request revoked");
                return SpliceKitV2RPCError(error);
            }
        }
    }
    return result;
}

typedef struct {
    char buffer[16 * 1024];
    size_t offset;
    size_t end;
} LineReader;

// Returns one line without its newline, or nil at the end of input. An
// unterminated line is never returned, because the request may be truncated.
// Most requests fit in the buffer and are not copied; the result is then valid
// until the next call. Only longer requests allocate memory.
static NSData *ReadLine(SpliceKitConnectionV2 *c, int fd, LineReader *reader, BOOL *tooLong) {
    NSMutableData *partial = nil;
    for (;;) {
        char *start = reader->buffer + reader->offset;
        size_t available = reader->end - reader->offset;
        char *newline = memchr(start, '\n', available);
        size_t count = newline ? (size_t)(newline - start) : available;
        if (count > kMaxRequestBytes - partial.length) { *tooLong = YES; return nil; }
        reader->offset += count + (newline != NULL);
        if (newline && !partial) return [NSData dataWithBytesNoCopy:start length:count freeWhenDone:NO];
        if (count) {
            if (!partial) partial = [NSMutableData new];
            [partial appendBytes:start length:count];
        }
        if (newline) return partial;
        for (;;) {
            // Set before consuming input: once the socket is empty, the close
            // monitor can see the end of input before this thread continues.
            SetAnswering(c, YES);
            ssize_t n = recv(fd, reader->buffer, sizeof(reader->buffer), 0);
            if (n > 0) { reader->offset = 0; reader->end = (size_t)n; break; }
            if (n == 0) return nil;
            if (errno == EINTR) continue;
            if (errno != EAGAIN && errno != EWOULDBLOCK) return nil;
            SetAnswering(c, NO);
            struct pollfd ready = {.fd = fd, .events = POLLIN};
            if (poll(&ready, 1, -1) < 0 && errno != EINTR) return nil;
        }
    }
}

void SpliceKitV2ServeClientFd(int fd, NSDictionary *(^fallback)(NSDictionary *)) {
    SpliceKitConnectionV2 *c = SpliceKitV2OpenConnection(fd);
    if (!c) { close(fd); return; }
    CFAbsoluteTime connectedAt = CFAbsoluteTimeGetCurrent();
    NSUInteger requestCount = 0;
    NSString *firstMethod = nil, *lastMethod = nil;
    @try {
        LineReader reader = {0};
        while (SpliceKitV2ConnectionIsLive(c)) {
            @autoreleasepool {
                BOOL tooLong = NO;
                NSData *data = ReadLine(c, fd, &reader, &tooLong);
                if (tooLong) {
                    ReplyWhenReady(c, @{@"jsonrpc": @"2.0", @"id": NSNull.null,
                        @"error": @{@"code": @(-32700), @"message": @"Request line exceeds 64 MiB"}});
                }
                if (!data) break;
                SpliceKitV2ArmCloseMonitor(c);
                id parsed = data.length && !memchr(data.bytes, '\0', data.length)
                    ? [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:NULL] : nil;
                NSDictionary *request = [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
                NSString *method = [request[@"method"] isKindOfClass:NSString.class] ? request[@"method"] : nil;
                NSDictionary *params = [request[@"params"] isKindOfClass:NSDictionary.class] ? request[@"params"] : @{};
                if (method.length) {
                    requestCount++;
                    if (!firstMethod) firstMethod = method;
                    lastMethod = method;
                }
                NSMutableDictionary *response = [@{@"jsonrpc": @"2.0", @"id": request[@"id"] ?: NSNull.null} mutableCopy];
                @try {
                    if (!parsed) {
                        response[@"error"] = @{@"code": @(-32700), @"message": @"Parse error"};
                    } else if (!request || !method) {
                        response[@"error"] = @{@"code": @(-32600), @"message":
                            request ? @"Invalid Request: method required" : @"Invalid Request: object required"};
                    } else {
                        WaitForQueue(c, NO);
                        if (SpliceKitV2SubscriptionRequest(c, request)) continue;
                        BOOL handled = NO;
                        NSDictionary *value;
                        if ([method isEqual:@"debug.loadPlugin"] &&
                            (params[@"mode"] || [params[@"action"] isEqual:@"status"])) {
                            // Explicit v2 loader requests never enter the legacy
                            // FCP prelude or allocate a plugin request context.
                            NSDictionary *loader = SpliceKitV2DebugLoad(params);
                            value = loader[@"error"] ? loader : @{@"result": loader};
                            handled = YES;
                        } else value = SpliceKitV2DispatchMethod(c, method, params, 20.0, &handled);
                        if (!handled) value = fallback(request);
                        if (value[@"error"]) response[@"error"] = value[@"error"];
                        else response[@"result"] = value[@"result"] ?: NSNull.null;
                    }
                } @catch (NSException *exception) {
                    SpliceKit_log(@"Exception handling request: %@ - %@", exception.name, exception.reason);
                    SpliceKit_sentryCaptureException(exception, @"runtime.rpc.exception",
                        @{@"method": method ?: @"<unknown>", @"params": params});
                    response[@"error"] = @{@"code": @(-32000), @"message":
                        [NSString stringWithFormat:@"Internal error: %@", exception.reason]};
                }
                if (!ReplyWhenReady(c, response)) break;
            }
        }
        WaitForQueue(c, YES);
    } @finally {
        SpliceKitV2CloseConnection(c);
        close(fd);
    }
    if (requestCount) {
        SpliceKit_log(@"Client session ended (requests=%lu first=%@ last=%@ duration=%.2fs)",
                      (unsigned long)requestCount, firstMethod, lastMethod, CFAbsoluteTimeGetCurrent() - connectedAt);
    }
}

BOOL SpliceKitV2RunLua(NSString *pluginId, BOOL (^initialize)(void)) {
    State(); [sLock lock];
    BOOL denied = sLoading || sStopping;
    for (NSDictionary *record in sImages)
        if ([record[@"pluginId"] isEqual:pluginId] && [record[@"pinned"] boolValue]) denied = YES;
    if (denied) { [sLock unlock]; return NO; }
    sLoading = YES; [sLuaIds addObject:pluginId]; [sLock unlock];
    @try { return initialize(); }
    @finally { [sLock lock]; sLoading = NO; [sLock unlock]; }
}
