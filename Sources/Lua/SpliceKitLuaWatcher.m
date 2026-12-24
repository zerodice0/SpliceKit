//
//  SpliceKitLuaWatcher.m
//  Watches Lua scripts, schedules reloads, and handles scripting RPC requests.
//

#import "SpliceKitLuaInternal.h"

// File watcher
static FSEventStreamRef sEventStream = NULL;
NSMutableSet<NSString *> *sWatchedPaths = nil;
NSMutableDictionary<NSString *, NSTimer *> *sDebounceTimers = nil;

static void SpliceKitLua_stopFileWatcher(void);

// ============================================================================
#pragma mark - File Watcher
// ============================================================================
static void SpliceKitLua_fsEventCallback(
    ConstFSEventStreamRef streamRef,
    void *info,
    size_t numEvents,
    void *eventPaths,
    const FSEventStreamEventFlags eventFlags[],
    const FSEventStreamEventId eventIds[])
{
    (void)streamRef; (void)info; (void)eventFlags; (void)eventIds;
    CFArrayRef paths = (CFArrayRef)eventPaths;

    for (size_t i = 0; i < numEvents; i++) {
        NSString *path = (__bridge NSString *)CFArrayGetValueAtIndex(paths, i);
        if (![path.pathExtension isEqualToString:@"lua"]) continue;

        // Only auto-execute files in auto/ directories
        BOOL isAuto = NO;
        for (NSString *watchPath in sWatchedPaths) {
            NSString *autoDir = [watchPath stringByAppendingPathComponent:@"auto"];
            if ([path hasPrefix:autoDir]) {
                isAuto = YES;
                break;
            }
        }
        if (!isAuto) continue;

        // Debounce: coalesce rapid events for the same file
        dispatch_async(dispatch_get_main_queue(), ^{
            NSTimer *existing = sDebounceTimers[path];
            [existing invalidate];
            sDebounceTimers[path] = [NSTimer scheduledTimerWithTimeInterval:0.1
                repeats:NO block:^(NSTimer *timer) {
                    (void)timer;
                    [sDebounceTimers removeObjectForKey:path];
                    SpliceKit_log(@"[Lua] File changed, executing: %@", [path lastPathComponent]);
                    // Dispatch to a global queue, NOT sLuaQueue.
                    // SpliceKitLua_executeFile does its own dispatch_sync to sLuaQueue,
                    // and from there Lua code may call SpliceKit_executeOnMainThread.
                    // Main thread must be free to service those calls.
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                        NSDictionary *result = SpliceKitLua_executeFile(path);
                        if (result[@"error"]) {
                            SpliceKit_log(@"[Lua] Error in %@: %@",
                                          [path lastPathComponent], result[@"error"]);
                        } else if ([result[@"output"] length] > 0) {
                            SpliceKit_log(@"[Lua] %@: %@",
                                          [path lastPathComponent], result[@"output"]);
                        }
                        // Broadcast to connected MCP clients
                        SpliceKit_broadcastEvent(@{
                            @"type": @"lua.fileExecuted",
                            @"file": [path lastPathComponent],
                            @"result": result ?: @{}
                        });
                    });
                }];
        });
    }
}

void SpliceKitLua_startFileWatcher(void) {
    [sWatchedPaths addObject:sScriptsDir];

    CFArrayRef pathsToWatch = (__bridge CFArrayRef)@[sScriptsDir];
    FSEventStreamContext ctx = {0, NULL, NULL, NULL, NULL};

    sEventStream = FSEventStreamCreate(
        kCFAllocatorDefault,
        &SpliceKitLua_fsEventCallback,
        &ctx,
        pathsToWatch,
        kFSEventStreamEventIdSinceNow,
        0.2,  // latency in seconds
        kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
    );

    if (sEventStream) {
        FSEventStreamSetDispatchQueue(sEventStream, dispatch_get_main_queue());
        FSEventStreamStart(sEventStream);
        SpliceKit_log(@"[Lua] File watcher started on %@", sScriptsDir);
    }
}

static void SpliceKitLua_stopFileWatcher(void) {
    if (sEventStream) {
        FSEventStreamStop(sEventStream);
        FSEventStreamInvalidate(sEventStream);
        FSEventStreamRelease(sEventStream);
        sEventStream = NULL;
    }
}

NSDictionary *SpliceKitLua_watchAction(NSString *action, NSString *path) {
    if ([action isEqualToString:@"add"] && path.length > 0) {
        // Expand tilde
        path = [path stringByExpandingTildeInPath];
        BOOL isDir = NO;
        if (![[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDir] || !isDir) {
            return @{@"error": [NSString stringWithFormat:@"directory not found: %@", path]};
        }
        [sWatchedPaths addObject:path];
        // Restart watcher with new paths
        SpliceKitLua_stopFileWatcher();
        SpliceKitLua_startFileWatcher();
        return @{@"status": @"added", @"watched_paths": [sWatchedPaths allObjects]};
    } else if ([action isEqualToString:@"remove"] && path.length > 0) {
        path = [path stringByExpandingTildeInPath];
        [sWatchedPaths removeObject:path];
        SpliceKitLua_stopFileWatcher();
        if (sWatchedPaths.count > 0) SpliceKitLua_startFileWatcher();
        return @{@"status": @"removed", @"watched_paths": [sWatchedPaths allObjects]};
    } else if ([action isEqualToString:@"list"]) {
        return @{@"watched_paths": [sWatchedPaths allObjects]};
    }
    return @{@"error": @"invalid action (use: add, remove, list)"};
}

// ============================================================================
#pragma mark - JSON-RPC Handlers
// ============================================================================
NSDictionary *SpliceKit_handleLuaExecute(NSDictionary *params) {
    NSString *code = params[@"code"];
    if (!code) return @{@"error": @"missing 'code' parameter"};
    return SpliceKitLua_execute(code);
}

NSDictionary *SpliceKit_handleLuaExecuteFile(NSDictionary *params) {
    NSString *path = params[@"path"];
    if (!path) return @{@"error": @"missing 'path' parameter"};
    return SpliceKitLua_executeFile(path);
}

NSDictionary *SpliceKit_handleLuaReset(NSDictionary *params) {
    (void)params;
    SpliceKitLua_reset();
    return @{@"status": @"ok"};
}

NSDictionary *SpliceKit_handleLuaGetState(NSDictionary *params) {
    (void)params;
    return SpliceKitLua_getState();
}

NSDictionary *SpliceKit_handleLuaWatch(NSDictionary *params) {
    NSString *action = params[@"action"] ?: @"list";
    NSString *path = params[@"path"] ?: @"";
    return SpliceKitLua_watchAction(action, path);
}
