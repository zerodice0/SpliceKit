#import "../../Sources/SpliceKitPluginV2.h"
#import "../../Sources/SpliceKitPlugins.h"
#import "../../Sources/SpliceKitPluginRegistry.h"
#import "FixtureAPI.h"
#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <unistd.h>

#define CHECK(condition) do { if (!(condition)) { fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #condition); exit(2); } } while (0)
static NSDictionary *(*Snapshot)(void);
static NSDictionary *(*Identity)(NSString *, NSError **);
static SpliceKitEventEnqueueResultV2 (*Emit)(NSString *, NSDictionary *, NSError **);
static NSString *root, *first;
static unsigned checks;
static NSString * const eventName = @"fcpAgent.media.existingXMLPreparation.completed";

@interface Endpoint : NSObject
@property int reader;
@property int peer;
@property(strong) SpliceKitConnectionV2 *connection;
@end
@implementation Endpoint
@end
static Endpoint *Open(void) {
    int fds[2]; CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
    int size = 4096; setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &size, sizeof(size));
    struct timeval timeout = {5, 0}; setsockopt(fds[1], SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    Endpoint *endpoint = [Endpoint new]; endpoint.reader = fds[0]; endpoint.peer = fds[1];
    endpoint.connection = SpliceKitV2OpenConnection(fds[0]); CHECK(endpoint.connection); return endpoint;
}
static void Close(Endpoint *endpoint) {
    SpliceKitV2CloseConnection(endpoint.connection); close(endpoint.reader); close(endpoint.peer);
}
static void Wait(dispatch_semaphore_t semaphore) {
    CHECK(dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
}
static void MainFence(void) {
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{ dispatch_semaphore_signal(semaphore); }); Wait(semaphore);
}
static dispatch_semaphore_t HoldMain(void) {
    dispatch_semaphore_t entered = dispatch_semaphore_create(0), release = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{ dispatch_semaphore_signal(entered); dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER); });
    Wait(entered); return release;
}
static NSDictionary *Read(int fd) {
    NSMutableData *data = [NSMutableData new]; char byte;
    for (;;) {
        ssize_t n = read(fd, &byte, 1); CHECK(n == 1);
        if (byte == '\n') break;
        [data appendBytes:&byte length:1]; CHECK(data.length <= 1024 * 1024);
    }
    NSDictionary *value = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    CHECK([value isKindOfClass:NSDictionary.class]); return value;
}
static void Write(int fd, NSDictionary *object) {
    NSMutableData *data = [[NSJSONSerialization dataWithJSONObject:object options:0 error:NULL] mutableCopy];
    [data appendBytes:"\n" length:1];
    NSUInteger offset = 0;
    while (offset < data.length) { ssize_t n = write(fd, (const char *)data.bytes + offset, data.length - offset); CHECK(n > 0); offset += n; }
}
static NSDictionary *Dispatch(Endpoint *endpoint, NSDictionary *params) {
    BOOL handled = NO;
    NSDictionary *response = SpliceKitV2DispatchMethod(endpoint.connection, @"fixture.one", params, 2.0, &handled);
    CHECK(handled); return response;
}
static NSDictionary *Subscribe(Endpoint *endpoint, int requestId) {
    CHECK(SpliceKitV2SubscriptionRequest(endpoint.connection, @{@"method": @"events.subscribe", @"id": @(requestId), @"params": @{@"patterns": @[eventName]}}));
    NSDictionary *ack = Read(endpoint.peer); CHECK([ack[@"id"] intValue] == requestId); return ack;
}
static void Bind(void) {
    void *handle = dlopen(first.fileSystemRepresentation, RTLD_NOW | RTLD_NOLOAD | RTLD_LOCAL); CHECK(handle);
    Snapshot = dlsym(handle, "FixtureSnapshot"); Identity = dlsym(handle, "FixtureIdentity"); Emit = dlsym(handle, "FixtureEmit");
    CHECK(Snapshot && Identity && Emit); CHECK(dlclose(handle) == 0);
}
static NSDictionary *Install(void) {
    NSError *error = nil;
    setenv("SPLICEKIT_REENTRY_PATH", first.fileSystemRepresentation, 1);
    NSDictionary *receipt = SpliceKitV2DebugLoad(@{@"action": @"load", @"mode": @"pinnedV2", @"path": first, @"pluginId": @"one", @"dataPath": root});
    CHECK(!receipt[@"error"]); Bind();
    CHECK([Snapshot()[@"constructorReentryCode"] integerValue] == SpliceKitPluginDuplicateV2);
    CHECK(![Snapshot()[@"capabilitiesDuringInit"] boolValue]);
    CHECK(!SpliceKitPluginInstallPinnedV2(first, @"different.id", root, &error)); CHECK(error.code == SpliceKitPluginDuplicateV2);
    return receipt;
}
static unsigned Constructors(void) { return (unsigned)[NSData dataWithContentsOfFile:@(getenv("SPLICEKIT_FIXTURE_LOG"))].length; }
static void Loader(void) {
    NSDictionary *receipt = Install(); unsigned before = Constructors();
    for (NSString *name in @[@"alias.dylib", @"hardlink.dylib", @"copy.dylib", @"uuid-alias.dylib"]) {
        NSString *path = [root stringByAppendingPathComponent:name]; NSError *error = nil;
        CHECK(!SpliceKitPluginInstallPinnedV2(path, @"alias.id", root, &error)); CHECK(error.code == SpliceKitPluginDuplicateV2);
        CHECK(SpliceKitV2DebugLoad(@{@"action": @"load", @"path": path})[@"error"]);
        CHECK(SpliceKitV2DebugLoad(@{@"action": @"unload", @"path": path})[@"error"]);
    }
    CHECK(Constructors() == before);
    CHECK(SpliceKitPlugins_reloadPlugin(@"one")[@"error"]);
    CHECK(!SpliceKitV2RunLua(@"one", ^BOOL{ CHECK(NO); return NO; }));
    CHECK(SpliceKitV2DebugLoad(@{@"action": @"unload", @"path": receipt[@"providerImageIdentity"][@"path"]})[@"error"]);
    NSString *second = [root stringByAppendingPathComponent:@"fixture2.dylib"];
    NSError *error = nil;
    CHECK(!SpliceKitPluginInstallPinnedV2(second, @"one", root, &error)); CHECK(Constructors() == before);
    dispatch_group_t group = dispatch_group_create(); NSLock *lock = [NSLock new];
    __block unsigned successes = 0, failures = 0;
    dispatch_semaphore_t start = dispatch_semaphore_create(0);
    for (int i = 0; i < 2; i++) dispatch_group_async(group, dispatch_get_global_queue(0, 0), ^{
        Wait(start); NSError *failure = nil;
        BOOL ok = SpliceKitPluginInstallPinnedV2(second, @"two", root, &failure) != nil;
        [lock lock]; if (ok) successes++; else failures++; [lock unlock];
        CHECK(ok || failure.code == SpliceKitPluginDuplicateV2);
    });
    dispatch_semaphore_signal(start); dispatch_semaphore_signal(start);
    CHECK(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
    CHECK(successes == 1 && failures == 1 && Constructors() == before + 1);
    NSString *failed = [root stringByAppendingPathComponent:@"fixture3.dylib"];
    CHECK(!SpliceKitPluginInstallPinnedV2(failed, @"failed", root, &error)); CHECK(error.code == SpliceKitPluginInitErrorV2);
    CHECK(!SpliceKitV2HasMethod(@"fixture.failed"));
    CHECK(!SpliceKitPluginInstallPinnedV2(failed, @"retry", root, &error)); CHECK(error.code == SpliceKitPluginDuplicateV2);
    CHECK(SpliceKitV2DebugLoad(@{@"action": @"unload", @"path": failed})[@"error"]);
    CHECK(SpliceKitV2DebugLoad(@{@"action": @"load", @"mode": @"pinnedV2", @"path": first,
        @"pluginId": @"one", @"dataPath": root, @"extra": @YES})[@"error"]);
    CHECK([Snapshot()[@"initCount"] unsignedIntValue] == 1); checks = 10;
}
static NSInteger StatusError(NSDictionary *value) {
    CHECK([value[@"error"][@"code"] integerValue] == -32000);
    CHECK([value[@"error"][@"data"][@"domain"] isEqual:SpliceKitPluginErrorDomainV2]);
    return [value[@"error"][@"data"][@"code"] integerValue];
}
static NSDictionary *RegistryStatus(NSString *pluginId) {
    return SpliceKitV2DebugLoad(@{@"action": @"status", @"mode": @"pinnedV2", @"pluginId": pluginId});
}
static void ProviderPin(void) {
    Dl_info info; CHECK(dladdr((const void *)&SpliceKitPluginInstallPinnedV2, &info));
    NSString *provider = @(info.dli_fname);
    NSError *error = nil;
    CHECK(SpliceKitV2LoadLegacy(provider, @"legacy.provider", nil, &error));
    CHECK(!SpliceKitV2PluginIsProtected(@"legacy.provider"));
    NSDictionary *receipt = SpliceKitPluginInstallPinnedV2(first, @"provider-pin.fixture", root, &error);
    CHECK(receipt && !error);
    CHECK([receipt[@"loaderGuardPolicy"] isEqual:@"allSdkLoaderAliases"]);
    CHECK(SpliceKitV2PluginIsProtected(@"legacy.provider"));
    NSString *alias = [root stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    CHECK(symlink(provider.fileSystemRepresentation, alias.fileSystemRepresentation) == 0);
    for (NSString *path in @[provider, alias]) {
        NSDictionary *result = SpliceKitV2DebugLoad(@{@"action": @"unload", @"path": path});
        CHECK(StatusError(result) == SpliceKitPluginProtectedV2);
        CHECK(SpliceKitV2PluginIsProtected(@"legacy.provider"));
        CHECK([RegistryStatus(@"provider-pin.fixture") isEqual:receipt]);
    }
    checks = 3;
}
static void Status(void) {
    CHECK(StatusError(RegistryStatus(@"missing")) == SpliceKitPluginNotInstalledV2);
    CHECK(Constructors() == 0);
    NSArray *invalid = @[
        @{@"action": @"status", @"mode": @"pinnedV2"},
        @{@"action": @"status", @"mode": @"pinnedV2", @"pluginId": @0},
        @{@"action": @"status", @"mode": @"pinnedV2", @"pluginId": @""},
        @{@"action": @"status", @"mode": @"wrong", @"pluginId": @"status.one"},
        @{@"action": @"status", @"pluginId": @"status.one"},
        @{@"action": @"status", @"mode": @"pinnedV2", @"pluginId": @"status.one", @"path": first}
    ];
    for (NSDictionary *params in invalid)
        CHECK(StatusError(SpliceKitV2DebugLoad(params)) == SpliceKitPluginInvalidArgumentV2);
    CHECK(Constructors() == 0);
    NSString *path = [root stringByAppendingPathComponent:@"status-fixture.dylib"];
    NSDictionary *receipt = SpliceKitV2DebugLoad(@{@"action": @"load", @"mode": @"pinnedV2",
        @"path": path, @"pluginId": @"status.one", @"dataPath": root});
    CHECK(!receipt[@"error"]);
    void *handle = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_NOLOAD | RTLD_LOCAL); CHECK(handle);
    NSDictionary *(*snapshot)(void) = dlsym(handle, "StatusFixtureSnapshot");
    NSDictionary *(*capabilities)(void) = dlsym(handle, "StatusFixtureCapabilities");
    CHECK(snapshot && capabilities); CHECK(dlclose(handle) == 0);
    CHECK([snapshot()[@"constructorStatus"] integerValue] == SpliceKitPluginNotInstalledV2);
    CHECK([snapshot()[@"initializingStatus"] integerValue] == SpliceKitPluginNotInstalledV2);
    CHECK([RegistryStatus(@"status.one") isEqual:receipt]);
    CHECK([RegistryStatus(@"status.one") isEqual:capabilities()]);
    unsigned constructors = Constructors();
    // Registry proof must not reopen the installed image's pathname.
    NSString *heldPath = [root stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    CHECK(rename(path.fileSystemRepresentation, heldPath.fileSystemRepresentation) == 0);
    NSDictionary *whileAbsent = nil;
    @try { whileAbsent = RegistryStatus(@"status.one"); }
    @finally { CHECK(rename(heldPath.fileSystemRepresentation, path.fileSystemRepresentation) == 0); }
    CHECK([whileAbsent isEqual:receipt]);
    CHECK(Constructors() == constructors && [snapshot()[@"initializations"] unsignedIntValue] == 1);
    NSError *error = nil;
    NSString *legacyPath = [root stringByAppendingPathComponent:@"fixture2.dylib"];
    __block void (*registerLegacy)(NSString *);
    CHECK(SpliceKitV2LoadLegacy(legacyPath, @"legacy.status", ^BOOL(void *image) {
        registerLegacy = dlsym(image, "FixtureRegisterLegacyMethod");
        CHECK(registerLegacy);
        registerLegacy(@"legacy.status.initial");
        return YES;
    }, &error));
    CHECK(StatusError(RegistryStatus(@"legacy.status")) == SpliceKitPluginNotInstalledV2);
    registerLegacy(@"legacy.status.late");
    registerLegacy(@"legacy.status.replaced");
    SpliceKitMethodHandler replacement = ^NSDictionary *(NSDictionary *params) { return @{@"replacement": @YES}; };
    CHECK(SpliceKit_registerOwnedPluginMethod(@"legacy.status.replaced", replacement, @{}));
    for (NSString *method in @[@"legacy.status.initial", @"legacy.status.late"]) {
        BOOL handled = NO;
        CHECK([SpliceKit_dispatchPluginRequest(@{@"method": method}, &handled)[@"result"][@"kind"] isEqual:@2]);
        CHECK(handled);
    }
    CHECK(!SpliceKitV2DebugLoad(@{@"action": @"unload", @"path": legacyPath})[@"error"]);
    CHECK(![SpliceKitV2DebugLoad(@{@"action": @"list"})[@"plugins"] containsObject:legacyPath]);
    CHECK(SpliceKitV2DebugLoad(@{@"action": @"load", @"path": legacyPath})[@"error"]);
    void *retained = dlopen(legacyPath.fileSystemRepresentation, RTLD_NOW | RTLD_NOLOAD | RTLD_LOCAL);
    CHECK(retained);
    registerLegacy(@"legacy.status.late");
    for (NSString *method in @[@"legacy.status.initial", @"legacy.status.late"]) {
        BOOL handled = YES;
        CHECK(!SpliceKit_dispatchPluginRequest(@{@"method": method}, &handled) && !handled);
    }
    BOOL handled = NO;
    CHECK([SpliceKit_dispatchPluginRequest(@{@"method": @"legacy.status.replaced"}, &handled)[@"result"][@"replacement"] boolValue]);
    CHECK(handled && dlclose(retained) == 0);
    CHECK(!SpliceKitPluginInstallPinnedV2([root stringByAppendingPathComponent:@"fixture3.dylib"], @"failed.status", root, &error));
    CHECK(error.code == SpliceKitPluginInitErrorV2);
    CHECK(StatusError(RegistryStatus(@"failed.status")) == SpliceKitPluginNotInstalledV2);
    int pair[2]; CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    struct timeval timeout = {5, 0}; setsockopt(pair[1], SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    int server = pair[0]; dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        SpliceKitV2ServeClientFd(server, ^NSDictionary *(NSDictionary *request) { CHECK(NO); return nil; });
        dispatch_semaphore_signal(finished);
    });
    Write(pair[1], @{@"id": @70, @"method": @"debug.loadPlugin",
        @"params": @{@"action": @"status", @"mode": @"pinnedV2", @"pluginId": @"status.one"}});
    NSDictionary *wire = Read(pair[1]); CHECK([wire[@"id"] intValue] == 70);
    CHECK([wire[@"result"] isEqual:receipt]);
    Write(pair[1], @{@"id": @71, @"method": @"debug.loadPlugin",
        @"params": @{@"action": @"status", @"mode": @"pinnedV2", @"pluginId": @"missing"}});
    wire = Read(pair[1]); CHECK([wire[@"id"] intValue] == 71);
    CHECK(StatusError(wire) == SpliceKitPluginNotInstalledV2);
    int requestId = 72;
    for (NSDictionary *params in invalid) {
        Write(pair[1], @{@"id": @(requestId), @"method": @"debug.loadPlugin", @"params": params});
        wire = Read(pair[1]); CHECK([wire[@"id"] intValue] == requestId++);
        CHECK(StatusError(wire) == SpliceKitPluginInvalidArgumentV2);
    }
    close(pair[1]); Wait(finished); MainFence();
    CHECK([snapshot()[@"closes"] unsignedIntValue] == 0); // Status created no owner request context.
    CHECK([snapshot()[@"initializations"] unsignedIntValue] == 1);
    SpliceKitV2CloseAllConnections(); MainFence();
    CHECK(StatusError(RegistryStatus(@"status.one")) == SpliceKitPluginNotInstalledV2);
    checks = 10;
}
static void Contexts(void) {
    Install(); Endpoint *a = Open(); Endpoint *b = Open();
    NSDictionary *one = Dispatch(a, @{@"slot": @"a"})[@"result"];
    NSDictionary *two = Dispatch(a, @{@"slot": @"a2"})[@"result"];
    NSDictionary *three = Dispatch(b, @{@"slot": @"b"})[@"result"];
    CHECK([one[@"mainThread"] boolValue]);
    CHECK([one[@"identity"][@"connectionId"] isEqual:two[@"identity"][@"connectionId"]]);
    CHECK(![one[@"identity"][@"requestId"] isEqual:two[@"identity"][@"requestId"]]);
    CHECK(![one[@"identity"][@"connectionId"] isEqual:three[@"identity"][@"connectionId"]]);
    CHECK(Identity(@"a", NULL));
    CHECK(!SpliceKitV2SetLegacyMethod(@"fixture.one", ^{ CHECK(NO); }));
    BOOL handled = NO;
    CHECK(SpliceKitV2DispatchMethod(nil, @"fixture.one", @{}, 1, &handled)[@"error"] && handled);
    CHECK(Dispatch(a, @{@"slot": @"exception", @"throw": @YES})[@"error"]);
    CHECK(!Identity(@"exception", NULL));
    unsigned calls = [Snapshot()[@"invocations"] unsignedIntValue];
    dispatch_semaphore_t release = HoldMain();
    NSDictionary *late = SpliceKitV2DispatchMethod(a.connection, @"fixture.one", @{@"slot": @"late"}, 0.001, &handled);
    CHECK([late[@"error"][@"data"][@"code"] integerValue] == SpliceKitPluginTimeoutV2);
    SpliceKitV2CloseConnection(a.connection);
    CHECK(!Identity(@"a", NULL)); CHECK(Identity(@"b", NULL));
    dispatch_semaphore_signal(release); MainFence();
    CHECK([Snapshot()[@"invocations"] unsignedIntValue] == calls);
    CHECK(![Snapshot()[@"closeWasLive"] boolValue]);
    CHECK([Snapshot()[@"closes"] unsignedIntValue] == 1);
    SpliceKitV2CloseConnection(a.connection); MainFence();
    CHECK([Snapshot()[@"closes"] unsignedIntValue] == 1);
    Close(a); Close(b); MainFence(); checks = 9;
}
static void Events(void) {
    Install(); Endpoint *a = Open(); Endpoint *b = Open();
    Dispatch(a, @{@"slot": @"a"}); Dispatch(b, @{@"slot": @"b"});
    NSError *error = nil;
    CHECK(Emit(@"a", @{}, &error) == SpliceKitEventNotSubscribedV2);
    NSDictionary *ack = Subscribe(a, 1); Subscribe(b, 2);
    CHECK([ack[@"result"][@"connectionId"] isEqual:Identity(@"a", NULL)[@"connectionId"]]);
    NSMutableDictionary *payload = [@{@"state": @"before"} mutableCopy];
    CHECK(Emit(@"a", payload, &error) == SpliceKitEventEnqueuedV2); payload[@"state"] = @"after";
    NSDictionary *event = Read(a.peer); CHECK([event[@"params"][@"data"][@"state"] isEqual:@"before"]);
    CHECK(SpliceKitV2Reply(b.connection, @{@"id": @3, @"result": @"marker"}));
    CHECK([Read(b.peer)[@"id"] intValue] == 3); // a's targeted event did not reach b.
    NSDictionary *result = Dispatch(a, @{@"slot": @"a", @"emit": @{@"early": @YES}});
    CHECK(SpliceKitV2Reply(a.connection, @{@"id": @4, @"result": result[@"result"]}));
    CHECK([Read(a.peer)[@"method"] isEqual:@"event"]); CHECK([Read(a.peer)[@"id"] intValue] == 4);
    NSString *large = [@"x" stringByPaddingToLength:100000 withString:@"x" startingAtIndex:0];
    BOOL full = NO;
    for (int i = 0; i < 64; i++) {
        SpliceKitEventEnqueueResultV2 status = Emit(@"a", @{@"large": large}, &error);
        if (status == SpliceKitEventQueueFullV2) { full = YES; break; }
        CHECK(status == SpliceKitEventEnqueuedV2);
    }
    CHECK(full && error.code == SpliceKitPluginQueueFullV2);
    CHECK(SpliceKitV2SubscriptionRequest(a.connection, @{@"method": @"events.unsubscribe", @"id": @5}));
    BOOL sawAck = NO;
    for (int i = 0; i < 64 && !sawAck; i++) sawAck = [Read(a.peer)[@"id"] intValue] == 5;
    CHECK(sawAck); CHECK(Emit(@"a", @{}, &error) == SpliceKitEventNotSubscribedV2);
    CHECK(SpliceKitV2Reply(a.connection, @{@"id": @6, @"result": @"after unsubscribe"}));
    CHECK([Read(a.peer)[@"id"] intValue] == 6);
    int reused = a.reader; SpliceKitV2CloseConnection(a.connection); close(a.reader);
    int replacement[2]; CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, replacement) == 0);
    if (replacement[0] != reused) { CHECK(dup2(replacement[0], reused) == reused); close(replacement[0]); }
    SpliceKitConnectionV2 *fresh = SpliceKitV2OpenConnection(reused); CHECK(fresh);
    CHECK(Emit(@"a", @{@"stale": @YES}, &error) == SpliceKitEventConnectionClosedV2);
    CHECK(SpliceKitV2Reply(fresh, @{@"id": @7, @"result": @"new connection"}));
    CHECK([Read(replacement[1])[@"id"] intValue] == 7);
    SpliceKitV2CloseConnection(fresh); close(reused); close(replacement[1]); close(a.peer);
    Endpoint *c = Open(); BOOL failed = NO;
    for (int i = 0; i < 64; i++) if (!SpliceKitV2Reply(c.connection, @{@"result": large})) { failed = YES; break; }
    CHECK(failed && !SpliceKitV2ConnectionIsLive(c.connection));
    Close(c); Close(b); MainFence(); CHECK(![Snapshot()[@"closeWasLive"] boolValue]); checks = 11;
}
static void Framing(void) {
    Install(); int pair[2]; CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    struct timeval timeout = {5, 0}; setsockopt(pair[1], SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    int server = pair[0];
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        SpliceKitV2ServeClientFd(server, ^NSDictionary *(NSDictionary *request) {
            if ([request[@"method"] isEqual:@"debug.loadPlugin"]) {
                NSDictionary *value = SpliceKitV2DebugLoad(request[@"params"]);
                return value[@"error"] ? value : @{@"result": value};
            }
            return @{@"error": @{@"code": @(-32601), @"message": @"no fallback method"}};
        });
        dispatch_semaphore_signal(finished);
    });
    // A complete reply separates fragments; two later frames share one write.
    const char *prefix = "{\"id\":40,\"method\":\"missing\"}\n{\"id\":4";
    CHECK(write(pair[1], prefix, strlen(prefix)) == strlen(prefix));
    CHECK([Read(pair[1])[@"id"] intValue] == 40);
    const char *suffix = "1,\"method\":\"missing\"}\n{\"id\":42,\"method\":\"missing\"}\n";
    CHECK(write(pair[1], suffix, strlen(suffix)) == strlen(suffix));
    CHECK([Read(pair[1])[@"id"] intValue] == 41);
    CHECK([Read(pair[1])[@"id"] intValue] == 42);
    Write(pair[1], @{@"id": @1, @"method": @"events.subscribe", @"params": @{@"patterns": @[eventName]}});
    CHECK([Read(pair[1])[@"id"] intValue] == 1);
    Write(pair[1], @{@"id": @2, @"method": @"fixture.one", @"params": @{@"slot": @"wire", @"emit": @{@"wire": @YES}}});
    CHECK([Read(pair[1])[@"method"] isEqual:@"event"]);
    NSDictionary *response = Read(pair[1]); CHECK([response[@"id"] intValue] == 2); CHECK([response[@"result"][@"mainThread"] boolValue]);
    Write(pair[1], @{@"id": @3, @"method": @"events.unsubscribe"}); CHECK([Read(pair[1])[@"id"] intValue] == 3);
    Write(pair[1], @{@"id": @4, @"method": @"debug.loadPlugin", @"params": @{@"action": @"unload", @"path": first}});
    CHECK([Read(pair[1])[@"error"][@"data"][@"code"] integerValue] == SpliceKitPluginProtectedV2);
    close(pair[1]); Wait(finished); MainFence(); CHECK(!Identity(@"wire", NULL));
    // Incomplete NDJSON cannot create a v2 invocation.
    CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0); server = pair[0];
    unsigned before = [Snapshot()[@"invocations"] unsignedIntValue];
    dispatch_async(dispatch_get_global_queue(0, 0), ^{ SpliceKitV2ServeClientFd(server, ^NSDictionary *(NSDictionary *request) { CHECK(NO); return nil; }); dispatch_semaphore_signal(finished); });
    const char *partial = "{\"id\":9,\"method\":\"fixture.one\"}"; CHECK(write(pair[1], partial, strlen(partial)) == strlen(partial));
    shutdown(pair[1], SHUT_WR); Wait(finished); close(pair[1]); CHECK([Snapshot()[@"invocations"] unsignedIntValue] == before);
    // Non-socket transport admission must close the supplied invalid descriptor.
    int pipeFds[2]; CHECK(pipe(pipeFds) == 0); int invalidReader = pipeFds[1];
    SpliceKitV2ServeClientFd(invalidReader, ^NSDictionary *(NSDictionary *request) { CHECK(NO); return nil; });
    CHECK(fcntl(invalidReader, F_GETFD) == -1 && errno == EBADF); close(pipeFds[0]);
    SpliceKitV2CloseAllConnections(); MainFence();
    CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    CHECK(!SpliceKitV2OpenConnection(pair[0])); close(pair[0]); close(pair[1]); checks = 7;
}
int main(int argc, const char **argv) {
    @autoreleasepool {
        CHECK(argc == 3); root = @(argv[1]); first = [root stringByAppendingPathComponent:@"fixture1.dylib"];
        NSString *which = @(argv[2]);
        dispatch_async(dispatch_get_global_queue(0, 0), ^{
            @autoreleasepool {
                if ([which isEqual:@"loader"]) Loader(); else if ([which isEqual:@"contexts"]) Contexts();
                else if ([which isEqual:@"events"]) Events(); else if ([which isEqual:@"framing"]) Framing();
                else if ([which isEqual:@"status"]) Status(); else if ([which isEqual:@"provider-pin"]) ProviderPin(); else CHECK(NO);
                SpliceKitV2CloseAllConnections(); MainFence();
                NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"case": which, @"behaviorGroups": @(checks), @"status": @"passed"} options:0 error:NULL];
                fwrite(json.bytes, 1, json.length, stdout); fputc('\n', stdout); fflush(stdout); exit(0);
            }
        });
        CFRunLoopRun(); return 3;
    }
}
