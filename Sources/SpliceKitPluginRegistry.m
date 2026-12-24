#import "SpliceKitPluginRegistry.h"
#import "SpliceKit.h"
#import "PluginV2/SpliceKitPluginV2Internal.h"

static NSMutableDictionary<NSString *, SpliceKitMethodHandler> *sPluginHandlers = nil;
static NSMutableDictionary<NSString *, NSDictionary *> *sPluginMethodMeta = nil;
static NSMutableDictionary<NSString *, NSDictionary *> *sPluginManifests = nil;
static NSMutableDictionary<NSString *, NSObject *> *sPluginMethodRevisions;
static NSMutableDictionary<NSString *, NSString *> *sPluginMethodImages;
static NSString * const kLegacyInitScope = @"SpliceKit.PluginV2.LegacyInitScope";

@interface SpliceKitLegacyInitScope : NSObject
@property(nonatomic, copy) NSString *imagePath;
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
        sPluginMethodImages = [NSMutableDictionary new];
    });
}

SpliceKitLegacyInitScope *SpliceKit_beginLegacyPluginInit(NSString *imagePath) {
    NSMutableDictionary *thread = NSThread.currentThread.threadDictionary;
    if (thread[kLegacyInitScope])
        [NSException raise:NSInternalInconsistencyException format:@"nested legacy init scope"];
    SpliceKitLegacyInitScope *scope = [SpliceKitLegacyInitScope new];
    scope.imagePath = imagePath;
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
            @"image": sPluginMethodImages[method] ?: NSNull.null,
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
        __block __attribute__((objc_precise_lifetime)) NSArray *replaced = nil;
        SpliceKitV2RestoreLegacyMethod(method, change[@"revision"], previousReservation,
            [change[@"wasReserved"] boolValue], ^BOOL {
                @synchronized (sPluginHandlers) {
                    if (sPluginMethodRevisions[method] != change[@"revision"]) return NO;
                    replaced = @[(id)sPluginHandlers[method] ?: NSNull.null, sPluginMethodMeta[method] ?: NSNull.null];
                    id handler = change[@"handler"], metadata = change[@"metadata"];
                    if (handler == NSNull.null) [sPluginHandlers removeObjectForKey:method];
                    else sPluginHandlers[method] = handler;
                    if (metadata == NSNull.null) [sPluginMethodMeta removeObjectForKey:method];
                    else sPluginMethodMeta[method] = metadata;
                    id image = change[@"image"];
                    if (image == NSNull.null) [sPluginMethodImages removeObjectForKey:method];
                    else sPluginMethodImages[method] = image;
                    id previous = change[@"previousMethod"];
                    if (previous == NSNull.null) [sPluginMethodRevisions removeObjectForKey:method];
                    else sPluginMethodRevisions[method] = previous;
                    return YES;
                }
            });
    }
}

static NSString *SpliceKit_legacyHandlerImage(SpliceKitMethodHandler handler) {
    SpliceKitLegacyInitScope *scope = NSThread.currentThread.threadDictionary[kLegacyInitScope];
    if (scope.imagePath) return scope.imagePath;
    if (!handler) return nil;
    // The Block ABI's invoke pointer identifies the dylib even for late registrations.
    const struct {
        void *isa;
        int flags, reserved;
        void (*invoke)(void *, ...);
    } *block = (__bridge const void *)handler;
    Dl_info image;
    return dladdr((const void *)block->invoke, &image) && image.dli_fname ? @(image.dli_fname) : nil;
}

BOOL SpliceKit_registerOwnedPluginMethod(NSString *method, SpliceKitMethodHandler handler, NSDictionary *metadata) {
    if (!method) return NO;
    SpliceKit_ensurePluginRegistryInit();
    // Release replaced values after the registry unlocks; a block can own plugin objects.
    __block __attribute__((objc_precise_lifetime)) NSArray *replaced = nil;
    return SpliceKitV2MutateLegacyRegistration(method, SpliceKit_legacyHandlerImage(handler),
        ^BOOL(NSObject *previous, NSObject *revision, BOOL wasReserved, NSString *image) {
        @synchronized (sPluginHandlers) {
            RecordLegacyMutation(method, previous, revision, wasReserved);
            replaced = @[(id)sPluginHandlers[method] ?: NSNull.null, sPluginMethodMeta[method] ?: NSNull.null];
            sPluginHandlers[method] = [handler copy];
            sPluginMethodImages[method] = image;
            if (metadata) sPluginMethodMeta[method] = [metadata copy];
            return YES;
        }
    });
}

void SpliceKit_registerPluginMethod(NSString *method, SpliceKitMethodHandler handler, NSDictionary *metadata) {
    if (method && !SpliceKit_registerOwnedPluginMethod(method, handler, metadata)) {
        SpliceKit_log(@"[Plugin] Refusing legacy method registration: %@", method);
    }
}

static void SpliceKit_unregisterLegacyMethod(NSString *method, SpliceKitMethodHandler handler) {
    if (!method) return;
    SpliceKit_ensurePluginRegistryInit();
    __block __attribute__((objc_precise_lifetime)) NSArray *replaced = nil;
    SpliceKitV2MutateLegacyRegistration(method, nil,
        ^BOOL(NSObject *previous, NSObject *revision, BOOL wasReserved, NSString *image) {
        @synchronized (sPluginHandlers) {
            if (handler && sPluginHandlers[method] != handler) return NO;
            RecordLegacyMutation(method, previous, revision, wasReserved);
            replaced = @[(id)sPluginHandlers[method] ?: NSNull.null, sPluginMethodMeta[method] ?: NSNull.null];
            [sPluginHandlers removeObjectForKey:method];
            [sPluginMethodMeta removeObjectForKey:method];
            [sPluginMethodImages removeObjectForKey:method];
            return YES;
        }
    });
}

void SpliceKit_unregisterOwnedPluginMethod(NSString *method, SpliceKitMethodHandler handler) {
    if (handler) SpliceKit_unregisterLegacyMethod(method, handler);
}

void SpliceKit_unregisterPluginMethod(NSString *method) {
    SpliceKit_unregisterLegacyMethod(method, nil);
}

NSDictionary *SpliceKit_retireLegacyImageMethods(NSString *imagePath) {
    SpliceKit_ensurePluginRegistryInit();
    NSMutableDictionary *retired = [NSMutableDictionary new];
    @synchronized (sPluginHandlers) {
        for (NSString *method in sPluginMethodImages.allKeys) {
            if (![sPluginMethodImages[method] isEqual:imagePath]) continue;
            retired[method] = @[(id)sPluginHandlers[method] ?: NSNull.null,
                                sPluginMethodMeta[method] ?: NSNull.null];
            [sPluginHandlers removeObjectForKey:method];
            [sPluginMethodMeta removeObjectForKey:method];
            [sPluginMethodImages removeObjectForKey:method];
            [sPluginMethodRevisions removeObjectForKey:method];
        }
    }
    return retired;
}

void SpliceKit_registerPluginManifest(NSString *pluginId, NSDictionary *manifest) {
    if (!pluginId) return;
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
    if (!result) return @{@"error": @{@"code": @(-32000), @"message": @"Handler returned no result"}};
    id error = result[@"error"];
    if (error && ![error isKindOfClass:[NSDictionary class]]) {
        return @{@"error": @{@"code": @(-32000), @"message": error}};
    }
    // A main-thread timeout is always a top-level error.
    if ([error[@"code"] isEqual:@(-32001)]) return @{@"error": error};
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
