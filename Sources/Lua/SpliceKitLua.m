//
//  SpliceKitLua.m
//  Owns the persistent Lua 5.4 VM inside Final Cut Pro, including its sandbox,
//  execution limits, print capture, and script execution. The VM supports live
//  coding through FSEvents and an in-app REPL panel.
//

#import "SpliceKitLuaInternal.h"

// ============================================================================
#pragma mark - Globals
// ============================================================================
lua_State *sLuaState = NULL;
static dispatch_queue_t sLuaQueue = NULL;
static BOOL sLuaInitialized = NO;

// Print capture buffer (set during execution, read after)
static NSMutableString *sPrintBuffer = nil;

// Safety: execution timeout
NSDate *sExecutionStartTime = nil;
static const NSTimeInterval kExecutionTimeout = 30.0;

// Safety: memory limit (256 MB)
static size_t sLuaMemoryUsed = 0;
static const size_t kLuaMemoryLimit = 256 * 1024 * 1024;

// Scripts base directory
NSString *sScriptsDir = nil;

static void SpliceKitLua_sandboxStdlibs(lua_State *L);
static void SpliceKitLua_installTimeoutHook(lua_State *L);
static NSNumber *SpliceKitLua_elapsedMilliseconds(NSDate *startTime);

// ============================================================================
#pragma mark - Custom Allocator (Memory Limit)
// ============================================================================
static void *SpliceKitLua_alloc(void *ud, void *ptr, size_t osize, size_t nsize) {
    (void)ud;
    if (nsize == 0) {
        sLuaMemoryUsed -= osize;
        free(ptr);
        return NULL;
    }
    if (sLuaMemoryUsed - osize + nsize > kLuaMemoryLimit) {
        return NULL;  // Lua treats NULL return as out-of-memory error
    }
    sLuaMemoryUsed = sLuaMemoryUsed - osize + nsize;
    return realloc(ptr, nsize);
}

// ============================================================================
#pragma mark - Timeout Hook
// ============================================================================
void SpliceKitLua_timeoutHook(lua_State *L, lua_Debug *ar) {
    (void)ar;
    if (sExecutionStartTime &&
        [[NSDate date] timeIntervalSinceDate:sExecutionStartTime] > kExecutionTimeout) {
        luaL_error(L, "execution timed out (%.0f second limit)", kExecutionTimeout);
    }
}

static void SpliceKitLua_installTimeoutHook(lua_State *L) {
    // Fire every 100K instructions
    lua_sethook(L, SpliceKitLua_timeoutHook, LUA_MASKCOUNT, 100000);
}

static NSNumber *SpliceKitLua_elapsedMilliseconds(NSDate *startTime) {
    if (!startTime) return @0;
    NSTimeInterval elapsed = [[NSDate date] timeIntervalSinceDate:startTime] * 1000.0;
    if (elapsed < 0) elapsed = 0;
    return @((NSUInteger)elapsed);
}

// ============================================================================
#pragma mark - Print Capture
// ============================================================================
static int sk_print(lua_State *L) {
    int n = lua_gettop(L);
    for (int i = 1; i <= n; i++) {
        if (i > 1) [sPrintBuffer appendString:@"\t"];
        const char *s = luaL_tolstring(L, i, NULL);
        if (s) [sPrintBuffer appendFormat:@"%s", s];
        lua_pop(L, 1);  // pop the string from luaL_tolstring
    }
    [sPrintBuffer appendString:@"\n"];
    return 0;
}

// A synchronous queue hop may run inline or on another thread. Propagate
// the RPC scope in either case; the caller cannot use it until this returns.
void SpliceKitLua_runRPCOnQueue(dispatch_block_t work) {
    BOOL localDialogChecked = NO;
    BOOL *dialogCheck = SpliceKit_getRPCDialogCheck() ?: &localDialogChecked;
    SpliceKitRPCWaitStatus callerStatus = SpliceKit_getRPCWaitStatus();
    __block SpliceKitRPCWaitStatus finishedStatus = callerStatus;
    dispatch_sync(sLuaQueue, ^{
        BOOL *previousDialogCheck = SpliceKit_swapRPCDialogCheck(dialogCheck);
        SpliceKitRPCWaitStatus previousStatus = SpliceKit_swapRPCWaitStatus(callerStatus);
        @try {
            work();
        } @finally {
            finishedStatus = SpliceKit_swapRPCWaitStatus(previousStatus);
            SpliceKit_swapRPCDialogCheck(previousDialogCheck);
        }
    });
    if (finishedStatus != callerStatus) SpliceKit_swapRPCWaitStatus(finishedStatus);
}

// ============================================================================
#pragma mark - Sandbox Standard Libraries
// ============================================================================
static int sk_blocked(lua_State *L) {
    return luaL_error(L, "this function is disabled in SpliceKit for safety");
}

static void SpliceKitLua_sandboxStdlibs(lua_State *L) {
    // Block os.exit, os.execute
    lua_getglobal(L, "os");
    if (lua_istable(L, -1)) {
        lua_pushcfunction(L, sk_blocked);
        lua_setfield(L, -2, "exit");
        lua_pushcfunction(L, sk_blocked);
        lua_setfield(L, -2, "execute");
    }
    lua_pop(L, 1);

    // Block io.popen
    lua_getglobal(L, "io");
    if (lua_istable(L, -1)) {
        lua_pushcfunction(L, sk_blocked);
        lua_setfield(L, -2, "popen");
    }
    lua_pop(L, 1);

    // Remove debug.debug (interactive debugger)
    lua_getglobal(L, "debug");
    if (lua_istable(L, -1)) {
        lua_pushnil(L);
        lua_setfield(L, -2, "debug");
    }
    lua_pop(L, 1);
}

// ============================================================================
#pragma mark - VM Lifecycle
// ============================================================================
static void SpliceKitLua_createVM(void) {
    sLuaMemoryUsed = 0;
    sLuaState = lua_newstate(SpliceKitLua_alloc, NULL);
    if (!sLuaState) {
        SpliceKit_log(@"[Lua] Failed to create Lua state");
        return;
    }

    luaL_openlibs(sLuaState);
    SpliceKitLua_sandboxStdlibs(sLuaState);
    SpliceKitLua_registerSkModule(sLuaState);
    SpliceKitLua_installTimeoutHook(sLuaState);

    // Override print
    lua_pushcfunction(sLuaState, sk_print);
    lua_setglobal(sLuaState, "print");

    // Set package.path to include the lib/ directory
    if (sScriptsDir) {
        NSString *libDir = [sScriptsDir stringByAppendingPathComponent:@"lib"];
        NSString *pathAdd = [NSString stringWithFormat:@";%@/?.lua;%@/?/init.lua", libDir, libDir];
        lua_getglobal(sLuaState, "package");
        lua_getfield(sLuaState, -1, "path");
        const char *currentPath = lua_tostring(sLuaState, -1);
        NSString *newPath = [NSString stringWithFormat:@"%s%@", currentPath ?: "", pathAdd];
        lua_pop(sLuaState, 1);
        lua_pushstring(sLuaState, [newPath UTF8String]);
        lua_setfield(sLuaState, -2, "path");
        lua_pop(sLuaState, 1);
    }

    SpliceKit_log(@"[Lua] VM initialized (Lua %s, memory limit %zu MB)",
                  LUA_VERSION_NUM > 500 ? LUA_RELEASE : "5.4", kLuaMemoryLimit / (1024*1024));
}

void SpliceKitLua_initialize(void) {
    if (sLuaInitialized) return;
    sLuaInitialized = YES;

    sLuaQueue = dispatch_queue_create("com.splicekit.lua", DISPATCH_QUEUE_SERIAL);
    sWatchedPaths = [NSMutableSet set];
    sDebounceTimers = [NSMutableDictionary dictionary];

    // Set up scripts directory
    NSString *appSupport = [NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
    sScriptsDir = [appSupport stringByAppendingPathComponent:@"SpliceKit/lua"];

    // Create directory structure
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *sub in @[@"", @"auto", @"lib", @"examples"]) {
        NSString *dir = [sScriptsDir stringByAppendingPathComponent:sub];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }

    dispatch_sync(sLuaQueue, ^{
        SpliceKitLua_createVM();
    });

    // Start watching the scripts directory
    SpliceKitLua_startFileWatcher();

    // Execute any scripts in auto/ on launch.
    // Use a global queue — SpliceKitLua_executeFile does its own dispatch_sync
    // to sLuaQueue, and Lua code may call back to main thread.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *autoDir = [sScriptsDir stringByAppendingPathComponent:@"auto"];
        NSArray *files = [fm contentsOfDirectoryAtPath:autoDir error:nil];
        for (NSString *file in files) {
            if ([file.pathExtension isEqualToString:@"lua"]) {
                NSString *path = [autoDir stringByAppendingPathComponent:file];
                SpliceKit_log(@"[Lua] Auto-executing: %@", file);
                NSDictionary *result = SpliceKitLua_executeFile(path);
                if (result[@"error"]) {
                    SpliceKit_log(@"[Lua] Error in %@: %@", file, result[@"error"]);
                }
            }
        }
    });
}

void SpliceKitLua_reset(void) {
    dispatch_sync(sLuaQueue, ^{
        if (sLuaState) {
            lua_close(sLuaState);
            sLuaState = NULL;
        }
        SpliceKitLua_createVM();
    });
    SpliceKit_log(@"[Lua] VM reset");
}

BOOL SpliceKitLua_isInitialized(void) {
    return sLuaInitialized && sLuaState != NULL;
}

// ============================================================================
#pragma mark - Execute
// ============================================================================
NSDictionary *SpliceKitLua_execute(NSString *code) {
    if (!sLuaState) return @{@"ok": @NO, @"error": @"Lua VM not initialized"};

    __block NSDictionary *result = nil;
    SpliceKitLua_runRPCOnQueue(^{
        sPrintBuffer = [NSMutableString string];
        NSDate *startTime = [NSDate date];
        sExecutionStartTime = startTime;

        lua_State *L = sLuaState;

        // Expression eval trick: try "return <code>" first
        NSString *exprCode = [NSString stringWithFormat:@"return %@", code];
        int loadStatus = luaL_loadstring(L, [exprCode UTF8String]);
        if (loadStatus != LUA_OK) {
            lua_pop(L, 1);  // pop error from failed attempt
            loadStatus = luaL_loadstring(L, [code UTF8String]);
        }

        if (loadStatus != LUA_OK) {
            const char *err = lua_tostring(L, -1);
            result = @{
                @"ok": @NO,
                @"error": @(err ?: "compilation error"),
                @"output": [sPrintBuffer copy],
                @"durationMs": SpliceKitLua_elapsedMilliseconds(startTime)
            };
            lua_pop(L, 1);
        } else {
            int callStatus = lua_pcall(L, 0, LUA_MULTRET, 0);
            if (callStatus != LUA_OK) {
                const char *err = lua_tostring(L, -1);
                result = @{
                    @"ok": @NO,
                    @"error": @(err ?: "runtime error"),
                    @"output": [sPrintBuffer copy],
                    @"durationMs": SpliceKitLua_elapsedMilliseconds(startTime)
                };
                lua_pop(L, 1);
            } else {
                // Collect return values
                int nresults = lua_gettop(L);
                NSString *resultStr = nil;
                if (nresults > 0) {
                    NSMutableArray *values = [NSMutableArray array];
                    for (int i = 1; i <= nresults; i++) {
                        const char *s = luaL_tolstring(L, i, NULL);
                        if (s) [values addObject:@(s)];
                        lua_pop(L, 1);  // pop tolstring result
                    }
                    resultStr = [values componentsJoinedByString:@"\t"];
                    lua_pop(L, nresults);  // pop all return values
                }

                NSMutableDictionary *d = [NSMutableDictionary dictionary];
                d[@"ok"] = @YES;
                d[@"output"] = [sPrintBuffer copy];
                d[@"durationMs"] = SpliceKitLua_elapsedMilliseconds(startTime);
                if (resultStr.length > 0) d[@"result"] = resultStr;
                result = d;
            }
        }

        sExecutionStartTime = nil;
        sPrintBuffer = nil;
    });

    return result;
}

NSDictionary *SpliceKitLua_executeFile(NSString *path) {
    if (!sLuaState) return @{@"ok": @NO, @"error": @"Lua VM not initialized"};

    // Resolve relative paths
    if (![path hasPrefix:@"/"]) {
        path = [sScriptsDir stringByAppendingPathComponent:path];
    }

    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        return @{
            @"ok": @NO,
            @"error": [NSString stringWithFormat:@"file not found: %@", path]
        };
    }

    __block NSDictionary *result = nil;
    SpliceKitLua_runRPCOnQueue(^{
        sPrintBuffer = [NSMutableString string];
        NSDate *startTime = [NSDate date];
        sExecutionStartTime = startTime;

        lua_State *L = sLuaState;
        int loadStatus = luaL_loadfile(L, [path UTF8String]);

        if (loadStatus != LUA_OK) {
            const char *err = lua_tostring(L, -1);
            result = @{
                @"ok": @NO,
                @"error": @(err ?: "file load error"),
                @"output": [sPrintBuffer copy],
                @"durationMs": SpliceKitLua_elapsedMilliseconds(startTime)
            };
            lua_pop(L, 1);
        } else {
            int callStatus = lua_pcall(L, 0, LUA_MULTRET, 0);
            if (callStatus != LUA_OK) {
                const char *err = lua_tostring(L, -1);
                result = @{
                    @"ok": @NO,
                    @"error": @(err ?: "runtime error"),
                    @"output": [sPrintBuffer copy],
                    @"durationMs": SpliceKitLua_elapsedMilliseconds(startTime)
                };
                lua_pop(L, 1);
            } else {
                int nresults = lua_gettop(L);
                NSString *resultStr = nil;
                if (nresults > 0) {
                    NSMutableArray *values = [NSMutableArray array];
                    for (int i = 1; i <= nresults; i++) {
                        const char *s = luaL_tolstring(L, i, NULL);
                        if (s) [values addObject:@(s)];
                        lua_pop(L, 1);
                    }
                    resultStr = [values componentsJoinedByString:@"\t"];
                    lua_pop(L, nresults);
                }

                NSMutableDictionary *d = [NSMutableDictionary dictionary];
                d[@"ok"] = @YES;
                d[@"output"] = [sPrintBuffer copy];
                d[@"durationMs"] = SpliceKitLua_elapsedMilliseconds(startTime);
                if (resultStr.length > 0) d[@"result"] = resultStr;
                result = d;
            }
        }

        sExecutionStartTime = nil;
        sPrintBuffer = nil;
    });

    return result;
}

// ============================================================================
#pragma mark - Get State
// ============================================================================
NSDictionary *SpliceKitLua_getState(void) {
    if (!sLuaState) return @{@"error": @"Lua VM not initialized"};

    __block NSDictionary *result = nil;
    dispatch_sync(sLuaQueue, ^{
        lua_State *L = sLuaState;

        // Memory usage
        int memKB = lua_gc(L, LUA_GCCOUNT, 0);

        // Enumerate globals
        NSMutableArray *globals = [NSMutableArray array];
        lua_pushglobaltable(L);
        lua_pushnil(L);
        while (lua_next(L, -2)) {
            const char *key = lua_tostring(L, -2);
            if (key) {
                // Skip standard library names
                NSString *name = @(key);
                static NSSet *stdlibs = nil;
                if (!stdlibs) stdlibs = [NSSet setWithArray:@[
                    @"_G", @"_VERSION", @"assert", @"collectgarbage", @"coroutine",
                    @"debug", @"dofile", @"error", @"getmetatable", @"io", @"ipairs",
                    @"load", @"loadfile", @"math", @"next", @"os", @"package", @"pairs",
                    @"pcall", @"print", @"rawequal", @"rawget", @"rawlen", @"rawset",
                    @"require", @"select", @"setmetatable", @"sk", @"string", @"table",
                    @"tonumber", @"tostring", @"type", @"utf8", @"warn", @"xpcall",
                ]];
                if (![stdlibs containsObject:name]) {
                    NSString *typeName = @(luaL_typename(L, -1));
                    [globals addObject:@{@"name": name, @"type": typeName}];
                }
            }
            lua_pop(L, 1);
        }
        lua_pop(L, 1);  // pop global table

        result = @{
            @"memory_kb": @(memKB),
            @"memory_limit_mb": @(kLuaMemoryLimit / (1024 * 1024)),
            @"globals": globals,
            @"watched_paths": [sWatchedPaths allObjects] ?: @[],
            @"scripts_dir": sScriptsDir ?: @"",
        };
    });

    return result;
}
