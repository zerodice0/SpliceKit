#import "SpliceKitPluginRegistry.h"
#import "SpliceKit.h"
#import "SpliceKitPluginV2.h"

static NSMutableDictionary<NSString *, SpliceKitMethodHandler> *sPluginHandlers = nil;
static NSMutableDictionary<NSString *, NSDictionary *> *sPluginMethodMeta = nil;
static NSMutableDictionary<NSString *, NSDictionary *> *sPluginManifests = nil;

static void SpliceKit_ensurePluginRegistryInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sPluginHandlers = [NSMutableDictionary dictionary];
        sPluginMethodMeta = [NSMutableDictionary dictionary];
        sPluginManifests = [NSMutableDictionary dictionary];
    });
}

void SpliceKit_registerPluginMethod(NSString *fullMethod,
                                     SpliceKitMethodHandler handler,
                                     NSDictionary *metadata) {
    SpliceKit_ensurePluginRegistryInit();
    BOOL accepted = SpliceKitV2SetLegacyMethod(fullMethod, ^{
        @synchronized (sPluginHandlers) {
            sPluginHandlers[fullMethod] = [handler copy];
            if (metadata) sPluginMethodMeta[fullMethod] = [metadata copy];
        }
    });
    if (!accepted) SpliceKit_log(@"[Plugin] Refusing replacement of v2 method: %@", fullMethod);
}

void SpliceKit_unregisterPluginMethod(NSString *method) {
    SpliceKit_ensurePluginRegistryInit();
    SpliceKitV2SetLegacyMethod(method, ^{
        @synchronized (sPluginHandlers) {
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
