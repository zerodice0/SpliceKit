//
//  SpliceKitLua.m
//  Owns the Lua VM, sandbox, execution limits, and script execution.
//

#import "SpliceKitLuaInternal.h"
#import <stdatomic.h>
#import <time.h>

lua_State *sLuaState = NULL;
NSString *sScriptsDir = nil;
static atomic_bool sLuaInitialized;
static char sLuaQueueKey;
static NSMutableString *sPrintBuffer;
static uint64_t sExecutionDeadline;
static const uint64_t kExecutionTimeout = 30 * NSEC_PER_SEC;
static const size_t kLuaMemoryLimit = 256 * 1024 * 1024;
static size_t sLuaMemoryUsed;

static dispatch_queue_t SpliceKitLua_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.splicekit.lua", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(queue, &sLuaQueueKey, &sLuaQueueKey, NULL);
    });
    return queue;
}

BOOL SpliceKitLua_onQueue(void) {
    return dispatch_get_specific(&sLuaQueueKey) != NULL;
}

void SpliceKitLua_runRPCOnQueue(dispatch_block_t work) {
    if (SpliceKitLua_onQueue()) {
        work();
        return;
    }
    // Main must remain available for calls made by an executing script.
    if ([NSThread isMainThread]) {
        [NSException raise:NSInternalInconsistencyException format:@"Lua cannot run synchronously on the main thread"];
    }
    BOOL localDialogChecked = NO;
    BOOL *dialogCheck = SpliceKit_getRPCDialogCheck() ?: &localDialogChecked;
    SpliceKitRPCWaitStatus callerStatus = SpliceKit_getRPCWaitStatus();
    __block SpliceKitRPCWaitStatus finishedStatus = callerStatus;
    __block id failure;
    dispatch_sync(SpliceKitLua_queue(), ^{
        BOOL *previousDialogCheck = SpliceKit_swapRPCDialogCheck(dialogCheck);
        SpliceKitRPCWaitStatus previousStatus = SpliceKit_swapRPCWaitStatus(callerStatus);
        @try {
            work();
        } @catch (id exception) {
            failure = exception;
        } @finally {
            finishedStatus = SpliceKit_swapRPCWaitStatus(previousStatus);
            SpliceKit_swapRPCDialogCheck(previousDialogCheck);
        }
    });
    if (finishedStatus != callerStatus) SpliceKit_swapRPCWaitStatus(finishedStatus);
    if (failure) @throw failure;
}

static void *SpliceKitLua_alloc(void *ud, void *ptr, size_t osize, size_t nsize) {
    size_t *used = ud;
    if (!ptr) osize = 0; // Lua passes a type tag for new allocations.
    if (nsize == 0) {
        *used -= osize;
        free(ptr);
        return NULL;
    }
    size_t retained = *used - osize;
    if (nsize > kLuaMemoryLimit - retained) return NULL;
    void *replacement = realloc(ptr, nsize);
    if (replacement) *used = retained + nsize;
    return replacement;
}

static uint64_t SpliceKitLua_now(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

uint64_t SpliceKitLua_beginExecution(void) {
    uint64_t previous = sExecutionDeadline;
    if (!previous) sExecutionDeadline = SpliceKitLua_now() + kExecutionTimeout;
    return previous;
}

void SpliceKitLua_endExecution(uint64_t previousDeadline) {
    sExecutionDeadline = previousDeadline;
}

static void SpliceKitLua_timeoutHook(lua_State *L, lua_Debug *ar) {
    (void)ar;
    if (sExecutionDeadline && SpliceKitLua_now() >= sExecutionDeadline) {
        luaL_error(L, "execution timed out (30 second limit)");
    }
}

static int SpliceKitLua_panic(lua_State *L) {
    @try {
        SpliceKit_log(@"[Lua] Panic: %@", SpliceKitLua_errorAtTop(L, @"unknown Lua error"));
    } @catch (NSException *exception) {
        (void)exception;
    }
    return 0;
}

static int SpliceKitLua_stringifyResults(lua_State *L) {
    int count = lua_gettop(L) - 1;
    for (int i = 2; i <= count + 1; i++) {
        luaL_tolstring(L, i, NULL);
        lua_replace(L, i);
    }
    return count;
}

SK_LUA_BRIDGE(static, sk_print) {
    int count = lua_gettop(L);
    SpliceKitLua_protect(L, SpliceKitLua_stringifyResults, NULL, count, count);
    for (int i = 1; i <= count; i++) {
        if (i > 1) [sPrintBuffer appendString:@"\t"];
        [sPrintBuffer appendString:SpliceKitLua_stringAt(L, i)];
    }
    [sPrintBuffer appendString:@"\n"];
    return 0;
}

static int sk_blocked(lua_State *L) {
    return luaL_error(L, "this function is disabled in SpliceKit for safety");
}

static void SpliceKitLua_disableFunction(lua_State *L, const char *lib, const char *name) {
    lua_getglobal(L, lib);
    lua_pushcfunction(L, sk_blocked);
    lua_setfield(L, -2, name);
    lua_pop(L, 1);
}

static int SpliceKitLua_setupVM(lua_State *L) {
    const char *pathAdd = lua_touserdata(L, 1);
    luaL_openlibs(L);
    SpliceKitLua_disableFunction(L, "os", "exit");
    SpliceKitLua_disableFunction(L, "os", "execute");
    SpliceKitLua_disableFunction(L, "io", "popen");
    lua_getglobal(L, "debug");
    lua_pushnil(L);
    lua_setfield(L, -2, "debug");
    lua_pushcfunction(L, sk_blocked);
    lua_setfield(L, -2, "sethook");
    lua_pop(L, 1);
    SpliceKitLua_registerSkModule(L);
    lua_pushcfunction(L, sk_print);
    lua_setglobal(L, "print");
    lua_getglobal(L, "package");
    lua_getfield(L, -1, "path");
    lua_pushstring(L, pathAdd);
    lua_concat(L, 2);
    lua_setfield(L, -2, "path");
    return 0;
}

static BOOL SpliceKitLua_createVM(void) {
    NSString *libDir = [sScriptsDir stringByAppendingPathComponent:@"lib"];
    NSString *pathAdd = [NSString stringWithFormat:@";%@/?.lua;%@/?/init.lua", libDir, libDir];
    lua_State *L = lua_newstate(SpliceKitLua_alloc, &sLuaMemoryUsed);
    if (!L) {
        SpliceKit_log(@"[Lua] Failed to create Lua state");
        return NO;
    }
    lua_atpanic(L, SpliceKitLua_panic);
    @try {
        SpliceKitLua_protect(L, SpliceKitLua_setupVM, (void *)pathAdd.UTF8String, 0, 0);
    } @catch (NSException *exception) {
        lua_close(L);
        SpliceKit_log(@"[Lua] VM setup failed: %@", exception.reason ?: exception.name);
        return NO;
    }
    lua_sethook(L, SpliceKitLua_timeoutHook, LUA_MASKCOUNT, 100000);
    sLuaState = L;
    atomic_store(&sLuaInitialized, true);
    SpliceKit_log(@"[Lua] VM initialized (%s, memory limit %zu MB)", LUA_RELEASE, kLuaMemoryLimit / (1024 * 1024));
    return YES;
}

void SpliceKitLua_initialize(void) {
    if (sScriptsDir) return;
    NSString *appSupport = [NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
    sScriptsDir = [appSupport stringByAppendingPathComponent:@"SpliceKit/lua"];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *sub in @[@"", @"auto", @"lib", @"examples"]) {
        [fm createDirectoryAtPath:[sScriptsDir stringByAppendingPathComponent:sub]
      withIntermediateDirectories:YES attributes:nil error:nil];
    }
    dispatch_async(SpliceKitLua_queue(), ^{
        @try {
            SpliceKitLua_createVM();
        } @catch (NSException *exception) {
            SpliceKit_log(@"[Lua] Initialization failed: %@", exception.reason ?: exception.name);
        }
    });
    SpliceKitLua_initializeWatcher();
}

void SpliceKitLua_runAutoScripts(void) {
    if (!sScriptsDir) return;
    NSString *autoDir = [sScriptsDir stringByAppendingPathComponent:@"auto"];
    for (NSString *file in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:autoDir error:nil]) {
        if (![file.pathExtension isEqualToString:@"lua"]) continue;
        SpliceKit_log(@"[Lua] Auto-executing: %@", file);
        NSDictionary *result = SpliceKitLua_executeFile([autoDir stringByAppendingPathComponent:file]);
        if (result[@"error"]) SpliceKit_log(@"[Lua] Error in %@: %@", file, result[@"error"]);
    }
}

NSDictionary *SpliceKitLua_resetResult(void) {
    if (SpliceKitLua_onQueue()) return @{@"error": @"Cannot reset Lua from a running script"};
    __block NSDictionary *result;
    @try {
        SpliceKitLua_runRPCOnQueue(^{
            if (!sScriptsDir) {
                result = @{@"error": @"Lua VM not initialized"};
                return;
            }
            if (sLuaState) {
                SpliceKitLua_unregisterMethods();
                lua_State *L = sLuaState;
                sLuaState = NULL;
                atomic_store(&sLuaInitialized, false);
                lua_close(L);
            }
            result = SpliceKitLua_createVM() ? @{@"status": @"ok"} : @{@"error": @"Could not recreate Lua VM"};
        });
    } @catch (NSException *exception) {
        return @{@"error": exception.reason ?: exception.name};
    }
    return result;
}

void SpliceKitLua_reset(void) {
    NSDictionary *result = SpliceKitLua_resetResult();
    if (result[@"error"]) SpliceKit_log(@"[Lua] Reset failed: %@", result[@"error"]);
}

BOOL SpliceKitLua_isInitialized(void) {
    return atomic_load(&sLuaInitialized);
}

static int SpliceKitLua_compileFile(lua_State *L) {
    const char *path = lua_touserdata(L, 1);
    if (luaL_loadfile(L, path) != LUA_OK) return lua_error(L);
    return 1;
}

static int SpliceKitLua_compileCode(lua_State *L, NSString *code) {
    return luaL_loadbuffer(L, code.UTF8String, [code lengthOfBytesUsingEncoding:NSUTF8StringEncoding], "=SpliceKit");
}

BOOL SpliceKitLua_isComplete(NSString *code) {
    size_t used = 0;
    lua_State *L = lua_newstate(SpliceKitLua_alloc, &used);
    if (!L) return YES;
    @try {
        int status = SpliceKitLua_compileCode(L, code);
        if (status == LUA_OK) return YES;
        NSString *statementError = SpliceKitLua_errorAtTop(L, @"");
        lua_pop(L, 1);
        status = SpliceKitLua_compileCode(L, [@"return " stringByAppendingString:code]);
        if (status != LUA_ERRSYNTAX) return YES;
        return ![statementError hasSuffix:@"<eof>"] &&
            ![SpliceKitLua_errorAtTop(L, @"") hasSuffix:@"<eof>"];
    } @finally {
        lua_close(L);
    }
}

static int SpliceKitLua_setPluginScope(lua_State *L) {
    const char *const *scope = lua_touserdata(L, 1);
    lua_pushglobaltable(L);
    int globals = lua_gettop(L);
    if (scope[1]) {
        lua_pushliteral(L, "package");
        lua_rawget(L, globals);
        if (!lua_istable(L, -1)) return luaL_error(L, "package is not a table");
        lua_pushliteral(L, "path");
        lua_pushvalue(L, -1);
        lua_rawget(L, -3);
        if (lua_type(L, -1) != LUA_TSTRING) return luaL_error(L, "package.path is not a string");
        if (!strstr(lua_tostring(L, -1), scope[1])) {
            lua_pushstring(L, scope[1]);
            lua_concat(L, 2);
            lua_rawset(L, -3);
        } else {
            lua_pop(L, 2);
        }
        lua_pop(L, 1);
    }
    lua_pushliteral(L, "_PLUGIN_ID");
    lua_rawget(L, globals);
    lua_pushliteral(L, "_PLUGIN_ID");
    lua_pushstring(L, scope[0]);
    lua_rawset(L, globals);
    return 1;
}

static int SpliceKitLua_restorePluginScope(lua_State *L) {
    lua_pushglobaltable(L);
    lua_pushliteral(L, "_PLUGIN_ID");
    lua_pushvalue(L, 2);
    lua_rawset(L, -3);
    return 0;
}

static NSDictionary *SpliceKitLua_run(NSString *source, BOOL isFile, NSString *pluginId, NSString *libPath) {
    if (SpliceKitLua_onQueue()) return @{@"ok": @NO, @"error": @"Cannot execute Lua from a running script"};
    __block NSDictionary *result;
    @try {
        SpliceKitLua_runRPCOnQueue(^{
            lua_State *L = sLuaState;
            if (!L) {
                result = @{@"ok": @NO, @"error": @"Lua VM not initialized"};
                return;
            }
            NSString *input = source;
            if (isFile && ![input hasPrefix:@"/"]) input = [sScriptsDir stringByAppendingPathComponent:input];
            if (isFile && ![[NSFileManager defaultManager] fileExistsAtPath:input]) {
                result = @{@"ok": @NO, @"error": [NSString stringWithFormat:@"file not found: %@", input]};
                return;
            }
            int top = lua_gettop(L);
            uint64_t start = SpliceKitLua_now();
            uint64_t previous = SpliceKitLua_beginExecution();
            BOOL restoreScope = NO;
            @try {
                sPrintBuffer = [NSMutableString string];
                if (pluginId) {
                    NSString *append = libPath ? [NSString stringWithFormat:@";%@/?.lua;%@/?/init.lua", libPath, libPath] : nil;
                    const char *scope[] = {pluginId.UTF8String, append.UTF8String};
                    SpliceKitLua_protect(L, SpliceKitLua_setPluginScope, scope, 0, 1);
                    restoreScope = YES;
                }
                int base = lua_gettop(L);
                int status;
                if (isFile) {
                    status = SpliceKitLua_pcall(L, SpliceKitLua_compileFile, (void *)input.fileSystemRepresentation, 0, 1);
                } else {
                    status = SpliceKitLua_compileCode(L, [@"return " stringByAppendingString:input]);
                    if (status == LUA_ERRSYNTAX) {
                        lua_pop(L, 1);
                        status = SpliceKitLua_compileCode(L, input);
                    }
                }
                NSString *fallback = isFile ? @"file load error" : @"compilation error";
                NSMutableString *value = nil;
                if (status == LUA_OK) {
                    fallback = @"runtime error";
                    status = lua_pcall(L, 0, LUA_MULTRET, 0);
                    int count = lua_gettop(L) - base;
                    if (status == LUA_OK && count > 0) {
                        status = SpliceKitLua_pcall(L, SpliceKitLua_stringifyResults, NULL, count, count);
                        if (status == LUA_OK) {
                            value = [NSMutableString string];
                            for (int i = 1; i <= count; i++) {
                                if (i > 1) [value appendString:@"\t"];
                                [value appendString:SpliceKitLua_stringAt(L, base + i)];
                            }
                        }
                    }
                }
                NSMutableDictionary *response = [@{
                    @"ok": status == LUA_OK ? @YES : @NO,
                    @"output": [sPrintBuffer copy],
                    @"durationMs": @((SpliceKitLua_now() - start) / NSEC_PER_MSEC)
                } mutableCopy];
                if (status != LUA_OK) response[@"error"] = SpliceKitLua_errorAtTop(L, fallback);
                else if (value.length) response[@"result"] = value;
                result = response;
            } @finally {
                SpliceKitLua_endExecution(previous);
                sPrintBuffer = nil;
                @try {
                    if (restoreScope) {
                        lua_settop(L, top + 1);
                        SpliceKitLua_protect(L, SpliceKitLua_restorePluginScope, NULL, 1, 0);
                    }
                } @finally {
                    lua_settop(L, top);
                }
            }
        });
    } @catch (NSException *exception) {
        return @{@"ok": @NO, @"error": exception.reason ?: exception.name};
    }
    return result;
}

NSDictionary *SpliceKitLua_execute(NSString *code) {
    if (!SpliceKit_jsonString(code)) return @{@"error": @"'code' must be a string"};
    return SpliceKitLua_run(code, NO, nil, nil);
}

NSDictionary *SpliceKitLua_executeFile(NSString *path) {
    if (!SpliceKit_jsonString(path).length) return @{@"error": @"'path' must be a non-empty string"};
    return SpliceKitLua_run(path, YES, nil, nil);
}

NSDictionary *SpliceKitLua_executePluginFile(NSString *path, NSString *pluginId, NSString *libPath) {
    return SpliceKitLua_run(path, YES, pluginId, libPath);
}

SK_LUA_BRIDGE(static, SpliceKitLua_collectState) {
    NSMutableArray *globals = (__bridge NSMutableArray *)lua_touserdata(L, 1);
    NSSet *stdlibs = [NSSet setWithArray:@[
        @"_G", @"_VERSION", @"assert", @"collectgarbage", @"coroutine", @"debug", @"dofile",
        @"error", @"getmetatable", @"io", @"ipairs", @"load", @"loadfile", @"math", @"next", @"os",
        @"package", @"pairs", @"pcall", @"print", @"rawequal", @"rawget", @"rawlen", @"rawset",
        @"require", @"select", @"setmetatable", @"sk", @"string", @"table", @"tonumber", @"tostring",
        @"type", @"utf8", @"warn", @"xpcall",
    ]];
    SpliceKitLua_checkStack(L, 3);
    lua_pushglobaltable(L);
    lua_pushnil(L);
    while (lua_next(L, -2)) {
        NSString *name = SpliceKitLua_stringAt(L, -2);
        if (name && ![stdlibs containsObject:name]) {
            [globals addObject:@{@"name": name, @"type": @(luaL_typename(L, -1))}];
        }
        lua_pop(L, 1);
    }
    return 0;
}

NSDictionary *SpliceKitLua_getState(void) {
    if (SpliceKitLua_onQueue()) return @{@"error": @"Cannot inspect Lua from a running script"};
    __block NSMutableDictionary *result;
    @try {
        SpliceKitLua_runRPCOnQueue(^{
            lua_State *L = sLuaState;
            if (!L) return;
            NSMutableArray *globals = [NSMutableArray array];
            SpliceKitLua_protect(L, SpliceKitLua_collectState, (__bridge void *)globals, 0, 0);
            result = [@{
                @"memory_kb": @(lua_gc(L, LUA_GCCOUNT, 0)),
                @"memory_limit_mb": @(kLuaMemoryLimit / (1024 * 1024)),
                @"globals": globals,
                @"scripts_dir": sScriptsDir,
            } mutableCopy];
        });
        if (!result) return @{@"error": @"Lua VM not initialized"};
        result[@"watched_paths"] = SpliceKitLua_watchAction(@"list", @"")[@"watched_paths"] ?: @[];
        return result;
    } @catch (NSException *exception) {
        return @{@"error": exception.reason ?: exception.name};
    }
}
