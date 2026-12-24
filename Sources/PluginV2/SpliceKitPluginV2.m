//
//  SpliceKitPluginV2.m
//  Owns the v2 plugin registry, including image admission, plugin ownership, and RPC method registration.
//

#import "SpliceKitPluginV2Internal.h"

NSString * const SpliceKitPluginErrorDomainV2 = @"SpliceKit.PluginV2";

NSLock *sLock;
static NSMutableArray *sImages;
NSMutableDictionary *sMethods;
static NSMutableSet *sLegacyNames;
static NSMutableDictionary<NSString *, NSObject *> *sLegacyRevisions;
static NSMutableSet *sLuaIds;

NSString *sGeneration;
static BOOL sLoading;
BOOL sStopping;

@implementation SpliceKitPluginOwnerV2
@end

void State(void) {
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

BOOL Fail(NSError **error, SpliceKitPluginErrorV2 code, NSString *message) {
    if (error) *error = [NSError errorWithDomain:SpliceKitPluginErrorDomainV2 code:code
                                      userInfo:@{NSLocalizedDescriptionKey: message}];
    return NO;
}
void Clear(NSError **error) { if (error) *error = nil; }

NSDictionary *SpliceKitV2RPCError(NSError *error) {
    return @{@"error": @{@"code": @(-32000), @"message": error.localizedDescription ?: @"SDK v2 error",
        @"data": @{@"domain": error.domain ?: SpliceKitPluginErrorDomainV2, @"code": @(error.code)}}};
}
BOOL String(id value) { return [value isKindOfClass:NSString.class] && [value length] > 0; }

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

BOOL OwnerValid(SpliceKitPluginOwnerV2 *owner, BOOL duringInit) {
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
                            SpliceKitLegacyInitScope *scope = SpliceKit_beginLegacyPluginInit(nil);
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
    SpliceKitLegacyInitScope *scope = nil;
    @try {
        scope = SpliceKit_beginLegacyPluginInit(identity[@"path"]);
        handle = dlopen([identity[@"path"] fileSystemRepresentation], RTLD_NOW | RTLD_LOCAL);
        NSDictionary *after = handle ? Image(identity[@"path"], NULL, error) : nil;
        if (handle && [after isEqual:identity]) ok = initialize ? initialize(handle) : YES;
        if (!ok) Fail(error, SpliceKitPluginImageErrorV2, @"legacy image initialization failed");
    } @catch (NSException *exception) { Fail(error, SpliceKitPluginExceptionV2, @"legacy image exception"); }
    @finally {
        @try { if (scope) SpliceKit_endLegacyPluginInit(scope, ok); }
        @finally {
            close(fd); [sLock lock];
            if (handle) record[@"handle"] = [NSValue valueWithPointer:handle];
            record[@"state"] = ok ? @"legacy" : @"failed"; sLoading = NO; [sLock unlock];
        }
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
        for (NSDictionary *r in sImages) if (![r[@"state"] isEqual:@"inactive"]) [paths addObject:r[@"image"][@"path"]];
        [sLock unlock]; return @{@"plugins": paths, @"count": @(paths.count)};
    }
    NSString *path = SpliceKit_jsonString(params[@"path"]), *binary = path;
    if ([path hasSuffix:@".bundle"] || [path hasSuffix:@".framework"]) binary = [NSBundle bundleWithPath:path].executablePath;
    NSError *error = nil;
    if ([action isEqual:@"load"]) {
        return SpliceKitV2LoadLegacy(binary, nil, nil, &error) ? @{@"status": @"ok", @"path": path, @"type": @"dylib"} : SpliceKitV2RPCError(error);
    }
    if ([action isEqual:@"unload"]) {
        NSDictionary *identity = Image(binary, NULL, &error);
        if (!identity) return SpliceKitV2RPCError(error);
        [sLock lock]; NSMutableDictionary *target = nil;
        for (NSMutableDictionary *r in sImages) if (SameImage(identity, r[@"image"])) { target = r; break; }
        if (![target[@"state"] isEqual:@"legacy"] || [target[@"pinned"] boolValue] || sLoading) {
            NSInteger code = [target[@"pinned"] boolValue] ? SpliceKitPluginProtectedV2 : SpliceKitPluginBusyV2;
            [sLock unlock]; Fail(&error, code, @"image cannot be deactivated"); return SpliceKitV2RPCError(error);
        }
        // A native plugin can leave timers, observers, and IMPs pointing into its image.
        target[@"state"] = @"inactive";
        __attribute__((objc_precise_lifetime)) NSDictionary *retired = SpliceKit_retireLegacyImageMethods(target[@"image"][@"path"]);
        for (NSString *name in retired) { [sLegacyNames removeObject:name]; [sLegacyRevisions removeObjectForKey:name]; }
        [sLock unlock];
        SpliceKit_log(@"[Plugin] Deactivated %@; native code stays loaded until restart", path);
        return @{@"status": @"ok", @"path": path, @"type": @"dylib"};
    }
    Fail(&error, SpliceKitPluginInvalidArgumentV2, @"unknown loader action"); return SpliceKitV2RPCError(error);
}

BOOL SpliceKitV2HasMethod(NSString *method) {
    State(); [sLock lock]; BOOL exists = sMethods[method] != nil; [sLock unlock]; return exists;
}

BOOL SpliceKitV2MutateLegacyRegistration(NSString *method, NSString *imagePath,
    BOOL (^mutation)(NSObject *, NSObject *, BOOL, NSString *)) {
    State(); [sLock lock];
    @try {
        if (sMethods[method]) return NO;
        NSString *owner = nil;
        if (imagePath) for (NSDictionary *record in sImages) {
            if (![record[@"image"][@"path"] isEqual:imagePath] || [record[@"pinned"] boolValue]) continue;
            if ([record[@"state"] isEqual:@"inactive"] || [record[@"state"] isEqual:@"failed"]) return NO;
            owner = imagePath;
            break;
        }
        NSObject *revision = [NSObject new];
        if (!mutation(sLegacyRevisions[method], revision, [sLegacyNames containsObject:method], owner)) return NO;
        sLegacyRevisions[method] = revision;
        [sLegacyNames addObject:method];
        return YES;
    } @finally { [sLock unlock]; }
}

BOOL SpliceKitV2MutateLegacyMethod(NSString *method, void (^mutation)(NSObject *, NSObject *, BOOL)) {
    return SpliceKitV2MutateLegacyRegistration(method, nil, ^BOOL(NSObject *previous, NSObject *revision,
                                                                 BOOL reserved, NSString *image) {
        mutation(previous, revision, reserved);
        return YES;
    });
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
