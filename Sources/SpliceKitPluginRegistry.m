#import "SpliceKitPluginRegistry.h"
#import "SpliceKit.h"
#import "SpliceKitPluginV2.h"

static NSMutableDictionary<NSString *, SpliceKitMethodHandler> *sPluginHandlers = nil;
static NSMutableDictionary<NSString *, NSDictionary *> *sPluginMethodMeta = nil;
static NSMutableDictionary<NSString *, NSDictionary *> *sPluginManifests = nil;
static NSMutableDictionary<NSString *, NSObject *> *sPluginMethodRevisions;
static NSString * const kLegacyInitScope = @"SpliceKit.PluginV2.LegacyInitScope";

@interface SpliceKitLegacyInitScope : NSObject
@property(nonatomic, strong) SpliceKitPluginOwnerV2 *owner;
@property(nonatomic, strong) NSThread *thread;
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *changes;
@end
@implementation SpliceKitLegacyInitScope
@end

static void SpliceKit_ensurePluginRegistryInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sPluginHandlers = [NSMutableDictionary dictionary];
        sPluginMethodMeta = [NSMutableDictionary dictionary];
        sPluginManifests = [NSMutableDictionary dictionary];
        sPluginMethodRevisions = [NSMutableDictionary new];
    });
}

SpliceKitLegacyInitScope *SpliceKit_beginLegacyPluginInit(SpliceKitPluginOwnerV2 *owner) {
    NSMutableDictionary *thread = NSThread.currentThread.threadDictionary;
    if (thread[kLegacyInitScope])
        [NSException raise:NSInternalInconsistencyException format:@"nested legacy init scope"];
    SpliceKitLegacyInitScope *scope = [SpliceKitLegacyInitScope new];
    scope.owner = owner;
    scope.thread = NSThread.currentThread;
    scope.changes = [NSMutableArray new];
    thread[kLegacyInitScope] = scope;
    return scope;
}

static void RecordLegacyMutation(NSString *method, NSObject *previousReservation,
                                 NSObject *revision, BOOL wasReserved) {
    SpliceKitLegacyInitScope *scope = NSThread.currentThread.threadDictionary[kLegacyInitScope];
    if (scope) {
        [scope.changes addObject:@{@"method": [method copy],
            @"handler": (id)sPluginHandlers[method] ?: NSNull.null,
            @"metadata": sPluginMethodMeta[method] ?: NSNull.null,
            @"previousMethod": sPluginMethodRevisions[method] ?: NSNull.null,
            @"previousReservation": previousReservation ?: NSNull.null,
            @"revision": revision, @"wasReserved": @(wasReserved)}];
    }
    sPluginMethodRevisions[method] = revision;
}

void SpliceKit_endLegacyPluginInit(SpliceKitLegacyInitScope *scope, BOOL succeeded) {
    NSMutableDictionary *thread = NSThread.currentThread.threadDictionary;
    if (scope.thread != NSThread.currentThread || thread[kLegacyInitScope] != scope)
        [NSException raise:NSInternalInconsistencyException format:@"legacy init scope mismatch"];
    [thread removeObjectForKey:kLegacyInitScope];
    if (succeeded) return;
    for (NSDictionary *change in scope.changes.reverseObjectEnumerator) {
        NSString *method = change[@"method"];
        NSObject *previousReservation = change[@"previousReservation"];
        if (previousReservation == NSNull.null) previousReservation = nil;
        SpliceKitV2RestoreLegacyMethod(method, change[@"revision"], previousReservation,
            [change[@"wasReserved"] boolValue], ^BOOL {
                @synchronized (sPluginHandlers) {
                    if (sPluginMethodRevisions[method] != change[@"revision"]) return NO;
                    id handler = change[@"handler"], metadata = change[@"metadata"];
                    if (handler == NSNull.null) [sPluginHandlers removeObjectForKey:method];
                    else sPluginHandlers[method] = handler;
                    if (metadata == NSNull.null) [sPluginMethodMeta removeObjectForKey:method];
                    else sPluginMethodMeta[method] = metadata;
                    id previous = change[@"previousMethod"];
                    if (previous == NSNull.null) [sPluginMethodRevisions removeObjectForKey:method];
                    else sPluginMethodRevisions[method] = previous;
                    return YES;
                }
            });
    }
}

void SpliceKit_registerPluginMethod(NSString *fullMethod,
                                     SpliceKitMethodHandler handler,
                                     NSDictionary *metadata) {
    SpliceKit_ensurePluginRegistryInit();
    BOOL accepted = SpliceKitV2MutateLegacyMethod(fullMethod, ^(NSObject *previous, NSObject *revision, BOOL wasReserved) {
        @synchronized (sPluginHandlers) {
            RecordLegacyMutation(fullMethod, previous, revision, wasReserved);
            sPluginHandlers[fullMethod] = [handler copy];
            if (metadata) sPluginMethodMeta[fullMethod] = [metadata copy];
        }
    });
    if (!accepted) SpliceKit_log(@"[Plugin] Refusing replacement of v2 method: %@", fullMethod);
}

void SpliceKit_unregisterPluginMethod(NSString *method) {
    SpliceKit_ensurePluginRegistryInit();
    SpliceKitV2MutateLegacyMethod(method, ^(NSObject *previous, NSObject *revision, BOOL wasReserved) {
        @synchronized (sPluginHandlers) {
            RecordLegacyMutation(method, previous, revision, wasReserved);
            [sPluginHandlers removeObjectForKey:method];
            [sPluginMethodMeta removeObjectForKey:method];
        }
    });
}

void SpliceKit_registerPluginManifest(NSString *pluginId, NSDictionary *manifest) {
    SpliceKit_ensurePluginRegistryInit();
    if (SpliceKitV2PluginIsProtected(pluginId)) return;
    @synchronized (sPluginHandlers) { sPluginManifests[pluginId] = [manifest copy]; }
}

// Exposed to SpliceKitBridgeMetadata.m so bridge.describe can merge plugin
// metadata with the built-in catalog.
NSDictionary *SpliceKit_getPluginMetadataSnapshot(void) {
    SpliceKit_ensurePluginRegistryInit();
    NSMutableDictionary *snapshot;
    @synchronized (sPluginHandlers) { snapshot = [sPluginMethodMeta mutableCopy]; }
    [snapshot addEntriesFromDictionary:SpliceKitV2Metadata()];
    return [snapshot copy];
}

// plugin.listMethods — returns all registered plugin methods + metadata
static NSDictionary *SpliceKit_handlePluginListMethods(NSDictionary *params) {
    SpliceKit_ensurePluginRegistryInit();
    NSMutableDictionary *metadata = [SpliceKit_getPluginMetadataSnapshot() mutableCopy];
    @synchronized (sPluginHandlers) {
        for (NSString *name in sPluginHandlers) if (!metadata[name]) metadata[name] = @{};
    }
    NSMutableArray *methods = [NSMutableArray new];
    for (NSString *name in metadata) {
        NSMutableDictionary *entry = [metadata[name] mutableCopy];
        entry[@"name"] = name; [methods addObject:entry];
    }
    return @{@"methods": methods, @"count": @(methods.count)};
}

// plugin.list — returns all loaded plugin manifests
static NSDictionary *SpliceKit_handlePluginList(NSDictionary *params) {
    SpliceKit_ensurePluginRegistryInit();
    @synchronized (sPluginHandlers) {
        return @{@"plugins": [sPluginManifests copy], @"count": @(sPluginManifests.count)};
    }
}

NSDictionary *SpliceKit_wrapRPCResult(NSDictionary *result) {
    if (result[@"error"] && ![result[@"error"] isKindOfClass:[NSDictionary class]]) {
        return @{@"error": @{@"code": @(-32000), @"message": result[@"error"]}};
    }
    return @{@"result": result};
}

NSDictionary *SpliceKit_dispatchPluginRequest(NSDictionary *request, BOOL *handled) {
    *handled = NO;
    NSString *method = request[@"method"];
    id rawParams = request[@"params"];
    NSDictionary *params = [rawParams isKindOfClass:[NSDictionary class]] ? rawParams : @{};
    NSDictionary *result;
    if ([method isEqualToString:@"plugin.listMethods"]) {
        result = SpliceKit_handlePluginListMethods(params);
    } else if ([method isEqualToString:@"plugin.list"]) {
        result = SpliceKit_handlePluginList(params);
    } else {
        SpliceKit_ensurePluginRegistryInit();
        SpliceKitMethodHandler handler;
        @synchronized (sPluginHandlers) { handler = sPluginHandlers[method]; }
        if (!handler) return nil;
        result = handler(params);
    }
    *handled = YES;
    return SpliceKit_wrapRPCResult(result);
}
