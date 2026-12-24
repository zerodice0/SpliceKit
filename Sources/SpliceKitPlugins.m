//
//  SpliceKitPlugins.m
//  SpliceKit — Plugin discovery and loading.
//
//  Scans ~/Library/Application Support/SpliceKit/plugins/ for directories
//  containing a plugin.json manifest. Supports Lua and native (dylib) plugins.
//
//  Loading order:
//  1. Discover all plugin.json manifests
//  2. Validate required fields and apiVersion
//  3. Topological sort by dependencies
//  4. For each plugin: set _PLUGIN_ID, load Lua init.lua / dlopen native dylib
//

#import "SpliceKitPlugins.h"
#import "SpliceKit.h"
#import "Lua/SpliceKitLuaInternal.h"
#import "SpliceKitPluginAPI.h"
#import "SpliceKitPluginV2.h"
#import <dlfcn.h>

// The universal dispatcher (defined in SpliceKitServer.m)
extern NSDictionary *SpliceKit_handleRequest(NSDictionary *request);

// Current API version. Increment when adding new fields to SpliceKitPluginAPI.
static const int kPluginAPIVersion = 1;


// ============================================================================
#pragma mark - Manifest Parsing
// ============================================================================

static NSDictionary *SpliceKitPlugins_readManifest(NSString *pluginDir) {
    NSString *manifestPath = [pluginDir stringByAppendingPathComponent:@"plugin.json"];
    NSData *data = [NSData dataWithContentsOfFile:manifestPath];
    if (!data) return nil;

    NSError *error = nil;
    NSDictionary *manifest = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    if (error || ![manifest isKindOfClass:[NSDictionary class]]) {
        SpliceKit_log(@"[Plugin] Failed to parse %@: %@", manifestPath,
                      error.localizedDescription ?: @"not a JSON object");
        return nil;
    }
    return manifest;
}

static BOOL SpliceKitPlugins_validateManifest(NSDictionary *manifest, NSString *pluginDir) {
    NSArray *required = @[@"id", @"name", @"version"];
    for (NSString *key in required) {
        if (!SpliceKit_jsonString(manifest[key]).length) {
            SpliceKit_log(@"[Plugin] Missing or invalid '%@' in %@/plugin.json", key, pluginDir);
            return NO;
        }
    }

    id rawVersion = manifest[@"apiVersion"];
    NSNumber *apiVersion = SpliceKit_jsonNumber(rawVersion);
    if (rawVersion && ![apiVersion isEqualToNumber:@1] && ![apiVersion isEqualToNumber:@2]) {
        SpliceKit_log(@"[Plugin] Invalid or unsupported apiVersion in %@/plugin.json", pluginDir);
        return NO;
    }
    id entry = manifest[@"entry"];
    if (![entry isKindOfClass:[NSDictionary class]]) {
        SpliceKit_log(@"[Plugin] Missing or invalid 'entry' in %@/plugin.json", pluginDir);
        return NO;
    }
    for (NSString *key in @[@"native", @"lua"]) {
        id path = entry[key];
        if (path && !SpliceKit_jsonString(path).length) {
            SpliceKit_log(@"[Plugin] Invalid 'entry.%@' in %@/plugin.json", key, pluginDir);
            return NO;
        }
    }
    id deps = manifest[@"dependencies"];
    if (deps && ![deps isKindOfClass:[NSArray class]]) {
        SpliceKit_log(@"[Plugin] Invalid 'dependencies' in %@/plugin.json", pluginDir);
        return NO;
    }
    for (id dep in deps) {
        if (!SpliceKit_jsonString(dep).length) {
            SpliceKit_log(@"[Plugin] Invalid dependency ID in %@/plugin.json", pluginDir);
            return NO;
        }
    }
    return YES;
}

// ============================================================================
#pragma mark - Dependency Sorting
// ============================================================================

static NSArray<NSDictionary *> *SpliceKitPlugins_sortByDependencies(NSArray<NSDictionary *> *manifests) {
    NSMutableDictionary<NSString *, NSDictionary *> *byId = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *duplicates = [NSMutableSet new];
    for (NSDictionary *m in manifests) {
        NSString *pluginId = m[@"id"];
        if (byId[pluginId]) [duplicates addObject:pluginId];
        byId[pluginId] = m;
    }
    for (NSString *pluginId in duplicates) {
        [byId removeObjectForKey:pluginId];
        SpliceKit_log(@"[Plugin] Rejecting duplicate manifest ID: %@", pluginId);
    }

    NSMutableArray<NSDictionary *> *sorted = [NSMutableArray array];
    NSMutableSet<NSString *> *visited = [NSMutableSet set];
    NSMutableSet<NSString *> *visiting = [NSMutableSet set]; // cycle detection

    __block __weak BOOL (^weakVisit)(NSString *) = nil;
    BOOL (^visit)(NSString *) = nil;
    weakVisit = visit = ^BOOL(NSString *pluginId) {
        if ([visited containsObject:pluginId]) return YES;
        if ([visiting containsObject:pluginId]) {
            SpliceKit_log(@"[Plugin] Circular dependency detected involving %@", pluginId);
            return NO;
        }

        NSDictionary *m = byId[pluginId];
        if (!m) {
            SpliceKit_log(@"[Plugin] Missing dependency: %@", pluginId);
            return NO;
        }

        [visiting addObject:pluginId];

        BOOL ok = YES;
        for (NSString *dep in m[@"dependencies"]) {
            BOOL (^strongVisit)(NSString *) = weakVisit;
            if (!strongVisit(dep)) {
                ok = NO;
                break;
            }
        }
        [visiting removeObject:pluginId];
        if (!ok) return NO;
        [visited addObject:pluginId];
        [sorted addObject:m];
        return YES;
    };

    for (NSDictionary *m in manifests) {
        if (![visited containsObject:m[@"id"]]) {
            if (!visit(m[@"id"])) {
                SpliceKit_log(@"[Plugin] Skipping %@ due to dependency issues", m[@"id"]);
            }
        }
    }

    return sorted;
}

// ============================================================================
#pragma mark - Native Plugin Loading
// ============================================================================

// Wrapper for SpliceKit_log that matches variadic C function pointer signature.
// The SpliceKitPluginAPI struct needs a function pointer, but SpliceKit_log is
// declared with NS_FORMAT_FUNCTION which is fine for direct calls but tricky
// for function pointers in a struct. We use this thin wrapper.
static void SpliceKitPlugins_logWrapper(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    SpliceKit_log(@"%@", msg);
}

// Keep exceptions inside the Objective-C side of the native plugin ABI.
// Timeouts remain sticky for the enclosing RPC, including this void callback.
void SpliceKitPlugins_executeOnMainThread(dispatch_block_t block) {
    @try {
        SpliceKit_executeOnMainThread(block);
    } @catch (NSException *exception) {
        SpliceKit_log(@"[Plugin] Main thread dispatch: %@", exception.reason ?: exception.name);
    }
}

static BOOL SpliceKitPlugins_loadNative(NSDictionary *manifest, NSString *pluginDir) {
    NSDictionary *entry = manifest[@"entry"];
    NSString *nativePath = entry[@"native"];
    if (!nativePath) return NO;

    NSString *fullPath = [pluginDir stringByAppendingPathComponent:nativePath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:fullPath]) {
        SpliceKit_log(@"[Plugin] Native binary not found: %@", fullPath);
        return NO;
    }

    NSString *pluginId = manifest[@"id"];
    NSString *dataPath = [pluginDir stringByAppendingPathComponent:@"data"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dataPath
                              withIntermediateDirectories:YES attributes:nil error:nil];

    // Build the API struct
    if ([manifest[@"apiVersion"] intValue] == 2) {
        NSError *error = nil;
        BOOL installed = SpliceKitPluginInstallPinnedV2(fullPath, pluginId, dataPath, &error) != nil;
        if (!installed) SpliceKit_log(@"[Plugin] v2 install failed: %@", error.localizedDescription);
        return installed;
    }
    SpliceKitPluginAPI api = {
        .apiVersion = kPluginAPIVersion,
        .pluginId = [pluginId UTF8String],
        .dataPath = [dataPath UTF8String],
        .registerMethod = SpliceKit_registerPluginMethod,
        .unregisterMethod = SpliceKit_unregisterPluginMethod,
        .log = SpliceKitPlugins_logWrapper,
        .executeOnMainThread = SpliceKitPlugins_executeOnMainThread,
        .executeOnMainThreadAsync = SpliceKit_executeOnMainThreadAsync,
        .broadcastEvent = SpliceKit_broadcastEvent,
        .storeHandle = SpliceKit_storeHandle,
        .resolveHandle = SpliceKit_resolveHandle,
        .releaseHandle = SpliceKit_releaseHandle,
        .swizzleMethod = SpliceKit_swizzleMethod,
        .unswizzleMethod = SpliceKit_unswizzleMethod,
        .callMethod = SpliceKit_handleRequest,
    };

    NSError *error = nil;
    BOOL loaded = SpliceKitV2LoadLegacy(fullPath, pluginId, ^BOOL(void *handle) {
        SpliceKitPluginInitFunc initFunc = (SpliceKitPluginInitFunc)dlsym(handle, "SpliceKitPlugin_init");
        if (!initFunc) return NO;
        SpliceKitPluginAPI localAPI = api;
        initFunc(&localAPI);
        return YES;
    }, &error);
    if (!loaded) SpliceKit_log(@"[Plugin] Native install failed: %@", error.localizedDescription);
    return loaded;
}

// ============================================================================
#pragma mark - Lua Plugin Loading
// ============================================================================

static BOOL SpliceKitPlugins_loadLua(NSDictionary *manifest, NSString *pluginDir) {
    NSString *pluginId = manifest[@"id"];
    NSString *luaEntry = manifest[@"entry"][@"lua"];
    if (!luaEntry) return NO;
    return SpliceKitV2RunLua(pluginId, ^BOOL{
        NSString *fullPath = [pluginDir stringByAppendingPathComponent:luaEntry];
        NSString *libDir = [pluginDir stringByAppendingPathComponent:@"lib"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:libDir]) libDir = nil;
        NSDictionary *result = SpliceKitLua_executePluginFile(fullPath, pluginId, libDir);
        if (result[@"error"]) {
            SpliceKit_log(@"[Plugin] Error loading Lua plugin %@: %@", pluginId, result[@"error"]);
            return NO;
        }
        SpliceKit_log(@"[Plugin] Loaded Lua plugin: %@", pluginId);
        return YES;
    });
}

// ============================================================================
#pragma mark - Public API
// ============================================================================

static void SpliceKitPlugins_loadAtLaunch(void) {
    NSString *appSupport = [NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
    NSString *pluginsDir = [appSupport stringByAppendingPathComponent:@"SpliceKit/plugins"];

    // Create plugins directory if it doesn't exist
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:pluginsDir withIntermediateDirectories:YES attributes:nil error:nil];

    // Discover plugins
    NSArray *contents = [fm contentsOfDirectoryAtPath:pluginsDir error:nil];
    if (!contents || contents.count == 0) {
        SpliceKit_log(@"[Plugin] No plugins found in %@", pluginsDir);
        return;
    }

    NSMutableArray<NSDictionary *> *manifests = [NSMutableArray array];

    for (NSString *name in contents) {
        @try {
            NSString *pluginDir = [pluginsDir stringByAppendingPathComponent:name];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:pluginDir isDirectory:&isDir] || !isDir) continue;

            NSDictionary *manifest = SpliceKitPlugins_readManifest(pluginDir);
            if (!manifest || !SpliceKitPlugins_validateManifest(manifest, pluginDir)) continue;

            NSString *pluginId = manifest[@"id"];
            NSString *disabledKey = [NSString stringWithFormat:@"SpliceKitPlugin.%@.disabled", pluginId];
            if ([[NSUserDefaults standardUserDefaults] boolForKey:disabledKey]) {
                SpliceKit_log(@"[Plugin] %@ is disabled, skipping", pluginId);
                continue;
            }

            NSMutableDictionary *enriched = [manifest mutableCopy];
            enriched[@"_dir"] = pluginDir;
            [manifests addObject:enriched];
        } @catch (NSException *exception) {
            SpliceKit_log(@"[Plugin] Could not discover %@: %@", name, exception.reason ?: exception.name);
        }
    }

    if (manifests.count == 0) {
        SpliceKit_log(@"[Plugin] No valid plugins found");
        return;
    }

    SpliceKit_log(@"[Plugin] Found %lu plugin(s), sorting by dependencies...",
                  (unsigned long)manifests.count);

    // Sort by dependencies
    NSArray<NSDictionary *> *sorted = SpliceKitPlugins_sortByDependencies(manifests);

    for (NSDictionary *manifest in sorted) {
        NSString *pluginId = manifest[@"id"];
        @try {
            if (SpliceKitV2PluginIsProtected(pluginId)) {
                SpliceKit_log(@"[Plugin] Refusing protected plugin reload: %@", pluginId);
                continue;
            }
            NSString *pluginDir = manifest[@"_dir"];
            SpliceKit_log(@"[Plugin] Loading %@ v%@ (%@)",
                          manifest[@"name"], manifest[@"version"], pluginId);
            NSString *dataDir = [pluginDir stringByAppendingPathComponent:@"data"];
            [fm createDirectoryAtPath:dataDir withIntermediateDirectories:YES attributes:nil error:nil];

            NSMutableDictionary *cleanManifest = [manifest mutableCopy];
            [cleanManifest removeObjectForKey:@"_dir"];
            SpliceKit_registerPluginManifest(pluginId, cleanManifest);

            NSDictionary *entry = manifest[@"entry"];
            __block BOOL loadedNative = NO;
            if (entry[@"native"]) {
                // Launch can keep the main thread busy longer than SpliceKit_executeOnMainThread
                // waits, and a skipped plugin could not load again in this session.
                dispatch_semaphore_t loaded = dispatch_semaphore_create(0);
                SpliceKit_executeOnMainThreadAsync(^{
                    @try {
                        loadedNative = SpliceKitPlugins_loadNative(manifest, pluginDir);
                    } @finally {
                        dispatch_semaphore_signal(loaded);
                    }
                });
                dispatch_semaphore_wait(loaded, DISPATCH_TIME_FOREVER);
            }
            BOOL loadedLua = entry[@"lua"] && SpliceKitPlugins_loadLua(manifest, pluginDir);
            if (!loadedNative && !loadedLua) {
                SpliceKit_log(@"[Plugin] %@ has no valid entry points", pluginId);
            }
        } @catch (NSException *exception) {
            SpliceKit_log(@"[Plugin] %@ failed to load: %@", pluginId, exception.reason ?: exception.name);
        }
    }

    SpliceKit_log(@"[Plugin] Finished loading %lu plugin(s)", (unsigned long)sorted.count);
}

void SpliceKitPlugins_loadAll(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            SpliceKitPlugins_loadAtLaunch();
        } @catch (NSException *exception) {
            SpliceKit_log(@"[Plugin] Discovery failed: %@", exception.reason ?: exception.name);
        }
        @try {
            SpliceKitLua_runAutoScripts();
        } @catch (NSException *exception) {
            SpliceKit_log(@"[Lua] Auto scripts failed: %@", exception.reason ?: exception.name);
        }
    });
}

NSDictionary *SpliceKitPlugins_reloadPlugin(NSString *pluginId) {
    if (!SpliceKit_jsonString(pluginId).length) return @{@"error": @"'pluginId' must be a non-empty string"};
    if (SpliceKitV2PluginIsProtected(pluginId)) {
        return @{@"error": @"process-lifetime protected plugin cannot reload"};
    }
    NSString *appSupport = [NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
    NSString *pluginsDir = [appSupport stringByAppendingPathComponent:@"SpliceKit/plugins"];

    // Find the plugin directory
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *contents = [fm contentsOfDirectoryAtPath:pluginsDir error:nil];
    for (NSString *name in contents) {
        NSString *pluginDir = [pluginsDir stringByAppendingPathComponent:name];
        NSDictionary *manifest = SpliceKitPlugins_readManifest(pluginDir);
        if (![pluginId isEqual:manifest[@"id"]]) continue;
        @try {
            if (SpliceKitPlugins_validateManifest(manifest, pluginDir) &&
                SpliceKitPlugins_loadLua(manifest, pluginDir)) {
                return @{@"status": @"ok", @"pluginId": pluginId, @"reloaded": @YES};
            }
        } @catch (NSException *exception) {
            SpliceKit_log(@"[Plugin] %@ failed to reload: %@", pluginId, exception.reason ?: exception.name);
        }
        return @{@"error": [NSString stringWithFormat:@"Failed to reload %@", pluginId]};
    }

    return @{@"error": [NSString stringWithFormat:@"Plugin not found: %@", pluginId]};
}
